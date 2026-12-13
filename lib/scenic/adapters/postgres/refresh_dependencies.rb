module Scenic
  module Adapters
    class Postgres
      class RefreshDependencies
        def self.call(name, adapter, connection, concurrently: false)
          new(name, adapter, connection, concurrently: concurrently).call
        end

        def initialize(name, adapter, connection, concurrently:)
          @name = name
          @adapter = adapter
          @connection = connection
          @concurrently = concurrently
        end

        def call
          dependencies.each do |schema, relation|
            quoted = [schema, relation]
              .map { |part| connection.quote_column_name(part) }
              .join(".")
            name = adapter_name(schema, relation, quoted)

            if name
              adapter.refresh_materialized_view(
                name,
                concurrently: concurrently,
              )
            else
              refresh_quoted(quoted)
            end
          end
        end

        private

        attr_reader :name, :adapter, :connection, :concurrently

        class DependencyParser
          def initialize(dependency_rows, view_oid)
            @dependency_rows = dependency_rows
            @view_oid = view_oid
          end

          # We're given one row per dependency edge from the SQL query:
          # [[view_oid, dependency_oid, dependency_schema, dependency_name]]
          #
          # Postgres identifies relations by OID, so we build the graph on OIDs
          # and use the Tsort module from the Standard Library to topologically
          # sort only the views reachable from the view we're refreshing. Tsort
          # returns dependencies before the views that depend on them, ending
          # with our view, so we drop that last entry and return the
          # [schema, name] pairs of everything that must be refreshed first.
          def to_sorted_array
            graph = Hash.new { |hash, key| hash[key] = [] }
            names = {}

            dependency_rows.each do |view, dependency, schema, relation|
              graph[Integer(view)] << Integer(dependency)
              names[Integer(dependency)] = [schema, relation]
            end

            each_node = lambda { |&b| b.call(view_oid) }
            each_child = lambda { |n, &b| graph.fetch(n, []).each(&b) }
            sorted = TSort.tsort(each_node, each_child)

            sorted[0...-1].map { |oid| names.fetch(oid) }
          end

          private

          attr_reader :dependency_rows, :view_oid
        end

        DEPENDENCY_SQL = <<-SQL.freeze
          SELECT DISTINCT
            class_for_rewrite.oid::bigint AS materialized_view,
            class_for_depend.oid::bigint AS depends_on,
            depend_namespace.nspname AS depends_on_schema,
            class_for_depend.relname AS depends_on_name
          FROM pg_rewrite AS rewrite
          JOIN pg_class AS class_for_rewrite ON rewrite.ev_class = class_for_rewrite.oid
          JOIN pg_depend AS depend ON rewrite.oid = depend.objid
          JOIN pg_class AS class_for_depend ON depend.refobjid = class_for_depend.oid
          JOIN pg_namespace AS depend_namespace ON depend_namespace.oid = class_for_depend.relnamespace
          WHERE class_for_depend.relkind = 'm'
          AND class_for_rewrite.relkind = 'm'
          AND class_for_depend.oid != class_for_rewrite.oid
          ORDER BY 1, 2;
        SQL

        private_constant "DependencyParser"
        private_constant "DEPENDENCY_SQL"

        def dependencies
          oid = view_oid
          return [] if oid.nil?

          rows = connection.select_rows(DEPENDENCY_SQL)
          DependencyParser.new(rows, oid).to_sorted_array
        end

        # Resolves the requested view the same way the REFRESH statement that
        # follows will, so unrelated views that share its name are ignored.
        def view_oid
          quoted_name = connection.quote(connection.quote_table_name(name))
          oid = connection.select_value(
            "SELECT to_regclass(#{quoted_name})::oid::bigint",
          )
          oid && Integer(oid)
        end

        # The adapter re-parses the name it is given, so only hand it a form
        # that parses back to exactly this schema and relation.
        def adapter_name(schema, relation, quoted)
          ["#{schema}.#{relation}", quoted].find do |candidate|
            connection.quote_table_name(candidate) == quoted
          end
        end

        def refresh_quoted(quoted)
          if concurrently
            connection.execute(
              "REFRESH MATERIALIZED VIEW CONCURRENTLY #{quoted};",
            )
          else
            connection.execute("REFRESH MATERIALIZED VIEW #{quoted};")
          end
        end
      end
    end
  end
end
