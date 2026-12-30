if Code.ensure_loaded?(Oban) do
  defmodule Ectomancer.ObanBridge do
    @moduledoc """
    Oban integration for Ectomancer.

    This module provides the `expose_oban_jobs/0` and `expose_oban_jobs/1` macros
    that automatically generate MCP tools for managing Oban job queues.

    ## Usage

        defmodule MyApp.MCP do
          use Ectomancer, authorize: fn actor, _ -> actor.role == :admin end

          # Expose all Oban job management tools (authorized via the server-level policy)
          expose_oban_jobs()

          # Or with a namespace prefix
          expose_oban_jobs(namespace: :background)
          # Generates: background_list_oban_queues, etc.
        end

    ## Generated Tools

    When Oban is available in the parent application, this macro generates:

      * `list_oban_queues` - List all queues with job statistics: the ones that the Oban
        instance of this node is configured to run, and any other queue that has jobs
      * `get_queue_depth` - Get job count for a specific queue
      * `list_stuck_jobs` - List executing jobs (optionally filterable)
      * `retry_job` - Retry a failed or discarded job by ID, as `Oban.retry_all_jobs/2`
        does. A job without attempts left gets one more
      * `cancel_job` - Cancel a job by ID, as `Oban.cancel_job/2` does. A running job is
        stopped. The job stays in the database as `cancelled` until Oban prunes it

    ## Optional Dependency

    Oban is an optional dependency. If Oban is not in the application's
    dependencies, the macro will generate no tools (silently).

    ## Configuration

    The tools query Oban.Job directly and require:

      * An Ecto repo configured in the parent application
      * Oban tables migrated in the database
      * Oban started in the application supervision tree

    When your Oban instance has a `:name`, pass it on:

        expose_oban_jobs(name: MyApp.Oban)

    Without a running instance the tools still read the jobs, and retry or cancel jobs
    that are not executing. A job that is executing can then not be cancelled, and
    idle queues are not listed.

    ## Authorization

    Mutating tools (`retry_job`, `cancel_job`) require effective authorization.
    At compile time `expose_oban_jobs/1` raises if a mutating tool is requested
    without an `:authorize` option (function, policy module, or action-specific
    rules) and without an explicit public opt-out (`authorize: :none` or
    `authorize: :public`). Authorization inherited from `use Ectomancer,
    authorize: ...` satisfies the guard. Read-only tools (`list_oban_queues`,
    `get_queue_depth`, `list_stuck_jobs`) are always allowed.

    A policy that returns `{:ok, :scoped, fun}` allows only some rows. These tools cannot
    apply that limit to jobs, so the call is refused. Pass `expose_oban_jobs` its own
    `:authorize` option when the server-level policy returns a scope.

        expose_oban_jobs(authorize: fn actor, _ -> actor.role == :admin end)

        expose_oban_jobs authorize: [
          all: fn actor, _ -> actor.role == :admin end,
          list_queues: :public
        ]

        # Explicit public opt-in (all tools, including retry/cancel)
        expose_oban_jobs(authorize: :none)

    The rules are named `list_queues`, `get_queue_depth`, `list_stuck_jobs`,
    `retry_job` and `cancel_job`. Authorization functions and policy modules receive
    the same names as the action.
    """

    alias Ectomancer.ObanBridge.Queries

    @mutating_oban_actions [:retry_job, :cancel_job]
    @oban_actions [:list_queues, :get_queue_depth, :list_stuck_jobs | @mutating_oban_actions]

    @doc false
    def actions, do: @oban_actions

    @doc """
    Exposes Oban job management tools.

    ## Options

      * `:namespace` - Prefix tool names with namespace (e.g., `:background` → `background_list_oban_queues`)
      * `:authorize` - Authorization configuration (function, policy module, or action-specific rules)
      * `:name` - Name of the Oban instance (default: `Oban`)

    ## Examples

        expose_oban_jobs(authorize: fn actor, _ -> actor.role == :admin end)
        # Generates: list_oban_queues, get_queue_depth, list_stuck_jobs, retry_job, cancel_job

        expose_oban_jobs(namespace: :jobs, authorize: fn actor, _ -> actor.role == :admin end)
        # Generates: jobs_list_oban_queues, jobs_get_queue_depth, etc.

        expose_oban_jobs authorize: [
          retry_job: fn actor, _ -> actor.role == :admin end,
          cancel_job: fn actor, _ -> actor.role == :admin end,
          list_queues: :public
        ]

        # Explicit public opt-in (all tools, including retry/cancel)
        expose_oban_jobs(authorize: :none)
    """
    defmacro expose_oban_jobs(opts \\ []) do
      if Code.ensure_loaded?(Oban) do
        opts = Ectomancer.Authorization.expand_option(opts, __CALLER__)
        namespace = Keyword.get(opts, :namespace)
        global_auth_raw = Ectomancer.fetch_global_auth(__CALLER__.module)

        auth_config =
          build_oban_auth_config(Keyword.get(opts, :authorize), global_auth_raw)

        validate_mutating_authorized!(opts[:authorize], global_auth_raw, auth_config)

        generate_oban_tools(namespace, Keyword.get(opts, :name, Oban), auth_config)
      else
        quote do
          :ok
        end
      end
    end

    # Fail closed: retry/cancel tools require effective authorization unless the
    # caller explicitly opts in to public mutation with `authorize: :none`.
    defp validate_mutating_authorized!(authorize_raw, global_auth_raw, auth_config) do
      unprotected =
        Enum.filter(@mutating_oban_actions, fn action ->
          is_nil(resolve_oban_handler(action, auth_config)) and
            not Ectomancer.Authorization.explicitly_public_opt_out?(
              authorize_raw,
              action
            ) and
            not Ectomancer.Authorization.explicitly_public_opt_out?(
              global_auth_raw,
              action
            )
        end)

      if unprotected != [] do
        raise ArgumentError, """
        `expose_oban_jobs` exposes mutating tool(s) #{inspect(unprotected)} without \
        effective authorization. Anonymous callers could retry or delete Oban jobs.

        To fix, either:
          * add real authorization, e.g. `expose_oban_jobs(authorize: fn actor, _action -> actor.role == :admin end)`
          * add action-specific rules, e.g. `expose_oban_jobs(authorize: [all: fn actor, _action -> actor.role == :admin end])`
          * explicitly opt in to public mutation with `expose_oban_jobs(authorize: :none)`
        """
      end
    end

    # The handler for each action, or nil for none
    defp build_oban_auth_config(authorize, global_raw) do
      server = Ectomancer.Authorization.parse_server_config(global_raw)
      own = Ectomancer.Authorization.parse_authorization_config(authorize, @oban_actions)

      Map.new(@oban_actions, fn action ->
        config = if own_rule?(authorize, own, action), do: own, else: server
        {action, Ectomancer.Authorization.handler_for(config, action)}
      end)
    end

    # The option replaces the server-level policy, except for actions that a
    # list of rules says nothing about.
    defp own_rule?(nil, _own, _action), do: false

    defp own_rule?(rules, own, action) when is_list(rules),
      do: not is_nil(own.global) or not is_nil(own.actions[action])

    defp own_rule?(_authorize, _own, _action), do: true

    defp resolve_oban_handler(action, auth_config), do: Map.fetch!(auth_config, action)

    defp generate_oban_tools(namespace, name, auth_config) do
      tools = [
        generate_list_queues_tool(
          namespace,
          name,
          resolve_oban_handler(:list_queues, auth_config)
        ),
        generate_get_queue_depth_tool(
          namespace,
          resolve_oban_handler(:get_queue_depth, auth_config)
        ),
        generate_list_stuck_jobs_tool(
          namespace,
          resolve_oban_handler(:list_stuck_jobs, auth_config)
        ),
        generate_retry_job_tool(namespace, name, resolve_oban_handler(:retry_job, auth_config)),
        generate_cancel_job_tool(namespace, name, resolve_oban_handler(:cancel_job, auth_config))
      ]

      quote do
        (unquote_splicing(tools))
      end
    end

    @doc false
    def build_tool_name(base_name, namespace) do
      if namespace do
        String.to_atom("#{namespace}_#{base_name}")
      else
        String.to_atom(base_name)
      end
    end

    @doc false
    def oban_authorize_call(nil), do: Ectomancer.Authorization.authorize_to_ast(nil)

    def oban_authorize_call(handler) do
      Ectomancer.Authorization.authorize_to_ast(handler)
    end

    defp generate_list_queues_tool(namespace, name, auth_handler) do
      tool_name = build_tool_name("list_oban_queues", namespace)

      quote do
        tool unquote(tool_name) do
          description("List all Oban queues with job statistics")
          unquote(oban_authorize_call(auth_handler))
          __generated_tool__(:list_queues, scopes: false)

          handle(fn _params, _actor ->
            Queries.list_queues(unquote(name))
          end)
        end
      end
    end

    defp generate_get_queue_depth_tool(namespace, auth_handler) do
      tool_name = build_tool_name("get_queue_depth", namespace)

      quote do
        tool unquote(tool_name) do
          description("Get job count for a specific Oban queue")
          param(:queue_name, :string, required: true)
          unquote(oban_authorize_call(auth_handler))
          __generated_tool__(:get_queue_depth, scopes: false)

          handle(fn params, _actor ->
            queue_name = params["queue_name"] || params[:queue_name]
            Queries.get_queue_depth(queue_name)
          end)
        end
      end
    end

    defp generate_list_stuck_jobs_tool(namespace, auth_handler) do
      tool_name = build_tool_name("list_stuck_jobs", namespace)

      quote do
        tool unquote(tool_name) do
          description("List executing/stuck Oban jobs with optional filters")
          param(:queue, :string)
          param(:worker, :string)
          param(:min_age_minutes, :integer)
          param(:limit, :integer)
          unquote(oban_authorize_call(auth_handler))
          __generated_tool__(:list_stuck_jobs, scopes: false)

          handle(fn params, _actor ->
            filters =
              %{
                queue: params["queue"] || params[:queue],
                worker: params["worker"] || params[:worker],
                min_age_minutes: params["min_age_minutes"] || params[:min_age_minutes],
                limit: params["limit"] || params[:limit]
              }
              |> Enum.reject(fn {_k, v} -> is_nil(v) end)
              |> Enum.into(%{})

            Queries.list_stuck_jobs(filters)
          end)
        end
      end
    end

    defp generate_retry_job_tool(namespace, name, auth_handler) do
      tool_name = build_tool_name("retry_job", namespace)

      quote do
        tool unquote(tool_name) do
          description("Retry a failed or discarded Oban job by ID")
          param(:job_id, :integer, required: true)
          unquote(oban_authorize_call(auth_handler))
          __generated_tool__(:retry_job, scopes: false)

          handle(fn params, _actor ->
            job_id = params["job_id"] || params[:job_id]
            Queries.retry_job(job_id, unquote(name))
          end)
        end
      end
    end

    defp generate_cancel_job_tool(namespace, name, auth_handler) do
      tool_name = build_tool_name("cancel_job", namespace)

      quote do
        tool unquote(tool_name) do
          description("Cancel an Oban job by ID, also while it is running")
          param(:job_id, :integer, required: true)
          unquote(oban_authorize_call(auth_handler))
          __generated_tool__(:cancel_job, scopes: false)

          handle(fn params, _actor ->
            job_id = params["job_id"] || params[:job_id]
            Queries.cancel_job(job_id, unquote(name))
          end)
        end
      end
    end

    @doc false
    defdelegate list_queues(), to: Ectomancer.ObanBridge.Queries
    @doc false
    def get_queue_depth(queue_name) when is_binary(queue_name),
      do: Queries.get_queue_depth(queue_name)

    @doc false
    def get_queue_depth(other),
      do: Queries.get_queue_depth(other)

    @doc false
    def list_stuck_jobs, do: Queries.list_stuck_jobs()
    @doc false
    defdelegate list_stuck_jobs(filters), to: Ectomancer.ObanBridge.Queries
    @doc false
    def retry_job(job_id) when is_integer(job_id),
      do: Queries.retry_job(job_id)

    @doc false
    def retry_job(other),
      do: Queries.retry_job(other)

    @doc false
    def cancel_job(job_id) when is_integer(job_id),
      do: Queries.cancel_job(job_id)

    @doc false
    def cancel_job(other),
      do: Queries.cancel_job(other)

    @doc false
    def repo, do: Queries.repo()
  end
else
  defmodule Ectomancer.ObanBridge do
    @moduledoc false

    @doc false
    def actions, do: [:list_queues, :get_queue_depth, :list_stuck_jobs, :retry_job, :cancel_job]

    defmacro expose_oban_jobs(_opts \\ []) do
      quote do
        :ok
      end
    end
  end
end
