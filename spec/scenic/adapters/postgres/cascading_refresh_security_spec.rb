require "spec_helper"

# Security properties for Scenic.database.refresh_materialized_view(cascade: true).
# These examples fail while cascading refresh walks unrelated materialized views.
module Scenic
  describe "cascading materialized view refresh" do
    # Roles outlive the transactional fixture. CREATE ROLE is not transactional.
    before(:all) do
      conn = ActiveRecord::Base.connection
      conn.execute("RESET ROLE")
      %w[app_s atk_s cascade_app cascade_atk].each do |schema|
        conn.execute("DROP SCHEMA IF EXISTS #{schema} CASCADE")
      end
      %w[scenic_app scenic_attacker cascade_app_owner cascade_attacker].each do |role|
        conn.execute("DROP ROLE IF EXISTS #{role}")
      end
      conn.execute(<<~SQL)
        CREATE ROLE cascade_app_owner NOLOGIN NOSUPERUSER NOBYPASSRLS
      SQL
      conn.execute(<<~SQL)
        CREATE ROLE cascade_attacker NOLOGIN NOSUPERUSER NOBYPASSRLS
      SQL
    end

    after(:all) do
      conn = ActiveRecord::Base.connection
      conn.execute("RESET ROLE")
      conn.execute("DROP SCHEMA IF EXISTS cascade_app CASCADE")
      conn.execute("DROP SCHEMA IF EXISTS cascade_atk CASCADE")
      conn.execute("DROP ROLE IF EXISTS cascade_app_owner")
      conn.execute("DROP ROLE IF EXISTS cascade_attacker")
    end

    before do
      connection.execute("RESET ROLE")
      connection.execute("CREATE SCHEMA cascade_app AUTHORIZATION cascade_app_owner")
      connection.execute("CREATE SCHEMA cascade_atk AUTHORIZATION cascade_attacker")

      as_role("cascade_app_owner") do
        connection.execute(<<~SQL)
          CREATE TABLE cascade_app.events (
            id integer PRIMARY KEY,
            label text NOT NULL
          )
        SQL
        connection.execute(<<~SQL)
          INSERT INTO cascade_app.events (id, label) VALUES (1, 'old')
        SQL
        connection.execute(<<~SQL)
          CREATE MATERIALIZED VIEW cascade_app.events_base AS
          SELECT id, label FROM cascade_app.events
        SQL
        connection.execute(<<~SQL)
          CREATE UNIQUE INDEX events_base_id_idx
          ON cascade_app.events_base (id)
        SQL
        connection.execute(<<~SQL)
          CREATE MATERIALIZED VIEW cascade_app.events_report AS
          SELECT id, label FROM cascade_app.events_base
        SQL
        connection.execute(<<~SQL)
          CREATE UNIQUE INDEX events_report_id_idx
          ON cascade_app.events_report (id)
        SQL
      end

      as_role("cascade_attacker") do
        connection.execute(<<~SQL)
          CREATE MATERIALIZED VIEW cascade_atk.aaa_src AS
          SELECT 1 AS id
        SQL
        connection.execute(<<~SQL)
          CREATE MATERIALIZED VIEW cascade_atk.aaa_leak AS
          SELECT id FROM cascade_atk.aaa_src
        SQL
        connection.execute("GRANT USAGE ON SCHEMA cascade_atk TO PUBLIC")
      end

      connection.execute(<<~SQL)
        INSERT INTO cascade_app.events (id, label) VALUES (2, 'new')
      SQL
    end

    after do
      connection.execute("RESET ROLE")
      connection.schema_search_path = '"$user", public'
      connection.execute("DROP SCHEMA IF EXISTS cascade_app CASCADE")
      connection.execute("DROP SCHEMA IF EXISTS cascade_atk CASCADE")
    end

    it "updates the requested view when an earlier unrelated view is owned by another role" do
      expect(report_labels).to eq(["old"])

      connection.schema_search_path = "cascade_app, public"
      as_role("cascade_app_owner") do
        Scenic.database.refresh_materialized_view(
          :events_report,
          cascade: true,
          concurrently: false,
        )
      end

      expect(report_labels).to match_array(source_labels)
    end

    it "updates the requested view when cascading concurrently past an unrelated view owned by another role" do
      expect(report_labels).to eq(["old"])

      as_role("cascade_app_owner") do
        Scenic.database.refresh_materialized_view(
          "cascade_app.events_report",
          cascade: true,
          concurrently: true,
        )
      end

      expect(report_labels).to match_array(source_labels)
    end

    it "updates the requested view when a superuser cascade reaches an unrelated view whose query fails" do
      expect(report_labels).to eq(["old"])

      as_role("cascade_attacker") do
        connection.execute(<<~SQL)
          CREATE FUNCTION cascade_atk.fail_refresh() RETURNS integer
          LANGUAGE sql AS $$ SELECT 1 $$
        SQL
        connection.execute("DROP MATERIALIZED VIEW cascade_atk.aaa_leak")
        connection.execute("DROP MATERIALIZED VIEW cascade_atk.aaa_src")
        connection.execute(<<~SQL)
          CREATE MATERIALIZED VIEW cascade_atk.aaa_src AS
          SELECT cascade_atk.fail_refresh() AS id
        SQL
        connection.execute(<<~SQL)
          CREATE MATERIALIZED VIEW cascade_atk.aaa_leak AS
          SELECT id FROM cascade_atk.aaa_src
        SQL
        connection.execute(<<~SQL)
          CREATE OR REPLACE FUNCTION cascade_atk.fail_refresh() RETURNS integer
          LANGUAGE plpgsql AS $$
          BEGIN
            RAISE EXCEPTION 'unrelated refresh failed';
          END $$
        SQL
      end

      Scenic.database.refresh_materialized_view(
        "cascade_app.events_report",
        cascade: true,
        concurrently: false,
      )

      expect(report_labels).to match_array(source_labels)
    end

    def connection
      ActiveRecord::Base.connection
    end

    def as_role(role)
      connection.execute("SET ROLE #{connection.quote_column_name(role)}")
      yield
    ensure
      connection.execute("RESET ROLE")
    end

    def report_labels
      connection.select_values(
        "SELECT label FROM cascade_app.events_report ORDER BY id",
      )
    end

    def source_labels
      connection.select_values(
        "SELECT label FROM cascade_app.events ORDER BY id",
      )
    end
  end
end
