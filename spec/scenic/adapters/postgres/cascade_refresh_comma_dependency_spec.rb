require "spec_helper"

module Scenic
  # A role that can create objects in its own schema, and cannot refresh
  # materialized views it does not own, can still name a materialized view with
  # a comma. Cascading refresh reads every materialized-view dependency in the
  # database. These examples require that refresh of the caller's view still
  # finishes and shows current rows.
  RSpec.describe "cascading refresh with a comma in another role's view name" do
    let(:connection) { ActiveRecord::Base.connection }

    before do
      reset_session
      drop_fixture
      create_roles
      create_application_views
      create_unrelated_comma_view
    end

    after do
      reset_session
      drop_fixture
    end

    it "refreshes the requested view inside the caller's transaction" do
      expect_creator_cannot_refresh_application_view

      connection.execute("BEGIN")
      connection.execute("SET ROLE scenic_app_owner")
      connection.execute("UPDATE source_rows SET label = 'fresh' WHERE id = 1")
      expect {
        database.refresh_materialized_view("downstream_data", cascade: true)
      }.not_to raise_error
      expect(connection.select_value("SELECT label FROM downstream_data"))
        .to eq("fresh")
    end

    it "refreshes the requested view when cascade is concurrent" do
      expect_creator_cannot_refresh_application_view
      connection.execute(
        "CREATE UNIQUE INDEX upstream_data_id_idx ON upstream_data (id)",
      )
      connection.execute(
        "CREATE UNIQUE INDEX downstream_data_id_idx ON downstream_data (id)",
      )

      connection.execute("SET ROLE scenic_app_owner")
      connection.execute("UPDATE source_rows SET label = 'fresh' WHERE id = 1")
      expect {
        database.refresh_materialized_view(
          "downstream_data",
          cascade: true,
          concurrently: true,
        )
      }.not_to raise_error
      expect(connection.select_value("SELECT label FROM downstream_data"))
        .to eq("fresh")
    end

    def database
      Scenic.database
    end

    def expect_creator_cannot_refresh_application_view
      connection.execute("SET ROLE scenic_limited_creator")
      expect {
        connection.execute(
          "REFRESH MATERIALIZED VIEW public.downstream_data",
        )
      }.to raise_error(
        ActiveRecord::StatementInvalid,
        /must be owner of materialized view/,
      )
    ensure
      connection.execute("RESET ROLE")
    end

    def create_roles
      connection.execute(<<~SQL)
        CREATE ROLE scenic_app_owner NOLOGIN NOSUPERUSER;
        CREATE ROLE scenic_limited_creator NOLOGIN NOSUPERUSER;
        GRANT USAGE, CREATE ON SCHEMA public TO scenic_app_owner;
        CREATE SCHEMA scenic_limited AUTHORIZATION scenic_limited_creator;
      SQL
    end

    def create_application_views
      connection.execute("SET ROLE scenic_app_owner")
      connection.execute(<<~SQL)
        CREATE TABLE source_rows (id integer PRIMARY KEY, label text);
        INSERT INTO source_rows (id, label) VALUES (1, 'stale');
        CREATE MATERIALIZED VIEW upstream_data AS
          SELECT id, label FROM source_rows;
        CREATE MATERIALIZED VIEW downstream_data AS
          SELECT id, label FROM upstream_data;
      SQL
    ensure
      connection.execute("RESET ROLE")
    end

    # The dependent view's name sorts before the application views. Its
    # dependency's name contains a comma, so the catalog array element is quoted.
    def create_unrelated_comma_view
      connection.execute("SET ROLE scenic_limited_creator")
      connection.execute(<<~SQL)
        CREATE MATERIALIZED VIEW scenic_limited."early,name" AS
          SELECT 1 AS n;
        CREATE MATERIALIZED VIEW scenic_limited.aaa_child AS
          SELECT n FROM scenic_limited."early,name";
      SQL
    ensure
      connection.execute("RESET ROLE")
    end

    def reset_session
      status = connection.raw_connection.transaction_status
      connection.execute("ROLLBACK") unless status == PG::PQTRANS_IDLE
    rescue ActiveRecord::StatementInvalid
      connection.reconnect!
    ensure
      connection.execute("RESET ROLE") if connection.active?
    end

    def drop_fixture
      reset_session
      connection.execute("DROP SCHEMA IF EXISTS scenic_limited CASCADE")
      connection.execute(
        "DROP MATERIALIZED VIEW IF EXISTS downstream_data CASCADE",
      )
      connection.execute(
        "DROP MATERIALIZED VIEW IF EXISTS upstream_data CASCADE",
      )
      connection.execute("DROP TABLE IF EXISTS source_rows CASCADE")
      %w[scenic_app_owner scenic_limited_creator].each do |role|
        next unless role_exists?(role)

        connection.execute("DROP OWNED BY #{role}")
        connection.execute("DROP ROLE #{role}")
      end
    end

    def role_exists?(role)
      connection.select_value(<<~SQL).present?
        SELECT 1 FROM pg_roles WHERE rolname = #{connection.quote(role)}
      SQL
    end
  end
end
