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
          dependencies.each do |dependency|
            adapter.refresh_materialized_view(
              dependency,
              concurrently: concurrently,
            )
          end
        end

        private

        attr_reader :name, :adapter, :connection, :concurrently

        class DependencyParser
          def initialize(raw_dependencies, view_to_refresh)
            @raw_dependencies = raw_dependencies
            @view_to_refresh = view_to_refresh
          end

          # We're given an array from the SQL query that looks kind of like this
          # [["view_name", "{'dependency_1', 'dependency_2'}"]]
          #
          # The rows only describe the view being refreshed and the materialized
          # views it transitively depends on. We parse that raw data into a hash
          # so we can use the Tsort module from the Standard Library to
          # topologically sort those out and refresh in the correct order.
          #
          # Once Tsort has worked its magic, we're given a sorted 1-D array
          # ["dependency_1", "dependency_2", "view_name"]
          #
          # The view being refreshed is dropped from that list since the caller
          # refreshes it itself.
          def to_sorted_array
            dependency_hash = parse_to_hash(raw_dependencies)
            tsort(dependency_hash) - [view_to_refresh]
          end

          private

          attr_reader :raw_dependencies, :view_to_refresh

          def parse_to_hash(dependency_rows)
            dependency_rows.each_with_object({}) do |row, hash|
              formatted_dependencies = row.last.tr("{}", "").split(",")
              formatted_dependencies.each do |dependency|
                hash[dependency] = [] unless hash[dependency]
              end
              hash[row.first] = formatted_dependencies
            end
          end

          def tsort(hash)
            each_node = lambda { |&b| hash.each_key(&b) }
            each_child = lambda { |n, &b| hash[n].each(&b) }
            TSort.tsort(each_node, each_child)
          end
        end

        RESOLVE_VIEW_SQL = <<-SQL.freeze
          SELECT class.oid, namespace.nspname || '.' || class.relname
          FROM pg_class AS class
          JOIN pg_namespace AS namespace ON namespace.oid = class.relnamespace
          WHERE class.oid = to_regclass(%<name>s::text)
          AND class.relkind = 'm';
        SQL

        DEPENDENCY_SQL = <<-SQL.freeze
          WITH RECURSIVE ancestors(view_oid, dependency_oid) AS (
            SELECT rewrite.ev_class, depend.refobjid
            FROM pg_rewrite AS rewrite
            JOIN pg_depend AS depend
              ON depend.classid = 'pg_rewrite'::regclass
              AND depend.objid = rewrite.oid
              AND depend.refclassid = 'pg_class'::regclass
            JOIN pg_class AS class_for_depend ON class_for_depend.oid = depend.refobjid
            WHERE rewrite.ev_class = %<oid>d
            AND class_for_depend.relkind = 'm'
            AND depend.refobjid <> rewrite.ev_class
            UNION
            SELECT rewrite.ev_class, depend.refobjid
            FROM ancestors
            JOIN pg_rewrite AS rewrite ON rewrite.ev_class = ancestors.dependency_oid
            JOIN pg_depend AS depend
              ON depend.classid = 'pg_rewrite'::regclass
              AND depend.objid = rewrite.oid
              AND depend.refclassid = 'pg_class'::regclass
            JOIN pg_class AS class_for_depend ON class_for_depend.oid = depend.refobjid
            WHERE class_for_depend.relkind = 'm'
            AND depend.refobjid <> rewrite.ev_class
          )
          SELECT rewrite_namespace.nspname || '.' || class_for_rewrite.relname AS materialized_view,
          array_agg(DISTINCT depend_namespace.nspname || '.' || class_for_depend.relname) AS depends_on
          FROM ancestors
          JOIN pg_class AS class_for_rewrite ON class_for_rewrite.oid = ancestors.view_oid
          JOIN pg_class AS class_for_depend ON class_for_depend.oid = ancestors.dependency_oid
          JOIN pg_namespace AS rewrite_namespace ON rewrite_namespace.oid = class_for_rewrite.relnamespace
          JOIN pg_namespace AS depend_namespace ON depend_namespace.oid = class_for_depend.relnamespace
          GROUP BY class_for_rewrite.relname, rewrite_namespace.nspname
          ORDER BY class_for_rewrite.relname;
        SQL

        private_constant "DependencyParser"
        private_constant "RESOLVE_VIEW_SQL"
        private_constant "DEPENDENCY_SQL"

        def dependencies
          view_oid, view_name = resolve_view
          return [] if view_oid.nil?

          raw_dependency_info = connection.select_rows(
            format(DEPENDENCY_SQL, oid: Integer(view_oid)),
          )
          DependencyParser.new(raw_dependency_info, view_name).to_sorted_array
        end

        # Resolves the name exactly as REFRESH MATERIALIZED VIEW will, honoring
        # the current search_path, so only the view that is about to be
        # refreshed and its own ancestors are considered.
        def resolve_view
          quoted_name = connection.quote(connection.quote_table_name(name.to_s))
          connection.select_rows(
            format(RESOLVE_VIEW_SQL, name: quoted_name),
          ).first
        end
      end
    end
  end
end
