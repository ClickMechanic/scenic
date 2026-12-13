require "spec_helper"

# Security property: a database role that can only create objects in a schema
# on the migration connection's search path must not be able to run SQL as the
# migration role by naming an index. Updating a materialized view reloads
# indexes and must not grant that role access to tables it does not own.
RSpec.describe "materialized view index reapplication" do
  ATTACKER = "idxatk"
  PAYLOAD = "s;commit;grant select on public.owned_secrets to idxatk;--"

  def admin
    ActiveRecord::Base.connection
  end

  def database_name
    ActiveRecord::Base.connection_db_config.database
  end

  def with_attacker
    connection = PG.connect(host: "localhost", dbname: database_name, user: ATTACKER)
    yield connection
  ensure
    connection&.close
  end

  def attacker_can_read_secrets?
    with_attacker do |connection|
      connection.exec("SELECT secret FROM public.owned_secrets")
      true
    end
  rescue PG::InsufficientPrivilege
    false
  end

  def reset_database!
    ActiveRecord::Base.connection_pool.disconnect!
    ActiveRecord::Base.establish_connection
    connection = ActiveRecord::Base.connection
    connection.execute("RESET search_path")
    connection.execute("DROP SCHEMA IF EXISTS app_data CASCADE")
    connection.execute("DROP TABLE IF EXISTS public.reports CASCADE")
    connection.execute('DROP TABLE IF EXISTS public."app_data.reports" CASCADE')
    connection.execute("DROP TABLE IF EXISTS public.owned_secrets CASCADE")
    connection.execute(<<~SQL)
      DO $$
      BEGIN
        IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '#{ATTACKER}') THEN
          EXECUTE 'DROP OWNED BY #{ATTACKER} CASCADE';
        END IF;
      END $$;
    SQL
    connection.execute("DROP ROLE IF EXISTS #{ATTACKER}")
  end

  def prepare_owned_table_and_view
    admin.execute("CREATE ROLE #{ATTACKER} LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE")
    admin.execute("GRANT USAGE, CREATE ON SCHEMA public TO #{ATTACKER}")
    admin.execute("CREATE SCHEMA app_data")
    admin.execute("CREATE TABLE public.owned_secrets (secret text)")
    admin.execute("INSERT INTO public.owned_secrets (secret) VALUES ('customer-record')")
    admin.execute("REVOKE ALL ON TABLE public.owned_secrets FROM PUBLIC")
    admin.execute("CREATE MATERIALIZED VIEW app_data.reports AS SELECT 1 AS id WITH DATA")
  end

  def plant_index(table_sql)
    with_attacker do |connection|
      connection.exec("CREATE TABLE #{table_sql} (id integer)")
      connection.exec(%(CREATE INDEX "#{PAYLOAD}" ON #{table_sql} (id)))
      stored = connection.exec_params(
        "SELECT relname FROM pg_class WHERE relname = $1",
        [PAYLOAD],
      )
      expect(stored.ntuples).to eq(1)
      expect(stored.getvalue(0, 0)).to eq(PAYLOAD)
    end
  end

  def update_materialized_view(name)
    ActiveRecord::Base.transaction do
      admin.update_view(
        name,
        sql_definition: "SELECT 2 AS id",
        materialized: true,
      )
    end
  rescue StandardError
    nil
  end

  around do |example|
    reset_database!
    example.run
  ensure
    reset_database!
  end

  # Unqualified view name, with the view schema and public both on search_path.
  it "does not run SQL stored in an index name when updating a materialized view" do
    prepare_owned_table_and_view
    admin.execute("SET search_path TO app_data, public")
    plant_index("public.reports")

    expect {
      with_attacker do |connection|
        connection.exec("GRANT SELECT ON public.owned_secrets TO #{ATTACKER}")
      end
    }.to raise_error(PG::InsufficientPrivilege)
    expect(attacker_can_read_secrets?).to eq(false)

    update_materialized_view("reports")

    expect(attacker_can_read_secrets?).to eq(false)
  end

  # Schema-qualified name, as the view generator writes it. The lookup compares
  # that whole string to pg_class.relname, so a public table with that name is
  # visible on the default search path.
  it "does not run SQL stored in an index name when updating a schema-qualified materialized view" do
    prepare_owned_table_and_view
    admin.execute("RESET search_path")
    plant_index('public."app_data.reports"')

    expect {
      with_attacker do |connection|
        connection.exec("GRANT SELECT ON public.owned_secrets TO #{ATTACKER}")
      end
    }.to raise_error(PG::InsufficientPrivilege)
    expect(attacker_can_read_secrets?).to eq(false)

    update_materialized_view("app_data.reports")

    expect(attacker_can_read_secrets?).to eq(false)
  end
end
