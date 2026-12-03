import Config

Alethea.RuntimeEnv.load_dotenv(".env")

if config_env() == :dev do
  # Development environment only: pick the database after .env is loaded
  # (dev.exs runs before it). Uses the shared Neon database when its port is
  # reachable, otherwise the local Docker Postgres. See Alethea.DevDatabase.
  {dev_db_source, dev_db_url} = Alethea.DevDatabase.select(System.get_env())

  IO.puts(
    :stderr,
    "[dev] Database: #{dev_db_source} (#{Alethea.DevDatabase.redact(dev_db_url)})"
  )

  config :alethea, Alethea.Repo, url: dev_db_url
  config :alethea, :dev_database_source, dev_db_source

  # The running summary (#394) follows the guided chain's local model
  # (LLM_MODEL) and the local endpoint set in config/dev.exs.
  config :alethea,
         Alethea.AI.Chains.RunningSummaryChain,
         [provider: :local] ++
           if(model = System.get_env("LLM_MODEL"), do: [model: model], else: [])

  telegram_client =
    case System.get_env("TELEGRAM_CLIENT_ADAPTER") do
      "req" -> Alethea.Telegram.Client.Req
      _ -> Alethea.Telegram.Client.Fake
    end

  config :alethea, :telegram_client, telegram_client
end

# Operators who can open the /admin pages (e.g. the launch waitlist).
# Comma-separated emails of registered professionals; empty means nobody.
if config_env() in [:dev, :prod] do
  config :alethea,
         :admin_emails,
         (System.get_env("ADMIN_EMAILS") || "")
         |> String.split(",")
         |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
         |> Enum.reject(&(&1 == ""))
end

# ## Paddle Billing (#453)
#
# Paid access is enforced only when PADDLE_WEBHOOK_SECRET is set; then
# PADDLE_API_KEY, PADDLE_CLIENT_TOKEN and PADDLE_PRICE_IDS (comma-separated)
# are required too. PADDLE_ENVIRONMENT is `sandbox` (default) or
# `production`. The synthetic demo profile (DEMO_SYNTHETIC_DATA=true) never
# enforces paid access.
if config_env() in [:dev, :prod] do
  paddle_env = fn name ->
    case System.get_env(name) do
      nil -> nil
      value -> if String.trim(value) == "", do: nil, else: String.trim(value)
    end
  end

  paddle_required = fn name ->
    paddle_env.(name) ||
      raise "environment variable #{name} is required when PADDLE_WEBHOOK_SECRET is set."
  end

  paddle_webhook_secret = paddle_env.("PADDLE_WEBHOOK_SECRET")
  paddle_demo_profile = System.get_env("DEMO_SYNTHETIC_DATA") == "true"

  if paddle_webhook_secret do
    paddle_environment =
      case paddle_env.("PADDLE_ENVIRONMENT") || "sandbox" do
        env when env in ["sandbox", "production"] -> env
        _ -> raise "environment variable PADDLE_ENVIRONMENT must be sandbox or production."
      end

    paddle_price_ids =
      "PADDLE_PRICE_IDS"
      |> paddle_required.()
      |> String.split(",", trim: true)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    if paddle_price_ids == [] do
      raise "environment variable PADDLE_PRICE_IDS must list at least one price id."
    end

    config :alethea, Alethea.Billing,
      enabled: not paddle_demo_profile,
      environment: paddle_environment,
      webhook_secret: paddle_webhook_secret,
      api_key: paddle_required.("PADDLE_API_KEY"),
      client_token: paddle_required.("PADDLE_CLIENT_TOKEN"),
      price_ids: paddle_price_ids
  end
end

if config_env() in [:dev, :prod] do
  real_telegram_client? =
    config_env() == :prod or System.get_env("TELEGRAM_CLIENT_ADAPTER") == "req"

  case System.get_env("TELEGRAM_CHAT_ID_PEPPER") do
    pepper when is_binary(pepper) and byte_size(pepper) > 0 ->
      if String.trim(pepper) == "" and real_telegram_client? do
        raise "TELEGRAM_CHAT_ID_PEPPER is missing or empty while the real Telegram client is enabled"
      end

      if String.trim(pepper) != "", do: config(:alethea, :telegram_chat_id_pepper, pepper)

    _missing ->
      if real_telegram_client? do
        raise "TELEGRAM_CHAT_ID_PEPPER is missing or empty while the real Telegram client is enabled"
      end
  end
end

if config_env() in [:dev, :prod] do
  config :alethea, Alethea.AI.EmotionAnalyzer,
    connect_timeout:
      String.to_integer(System.get_env("EMOTION_SIDECAR_CONNECT_TIMEOUT_MS", "2000")),
    receive_timeout:
      String.to_integer(System.get_env("EMOTION_SIDECAR_RECEIVE_TIMEOUT_MS", "30000")),
    max_batch_size: String.to_integer(System.get_env("EMOTION_SIDECAR_MAX_BATCH_SIZE", "32")),
    max_text_bytes: String.to_integer(System.get_env("EMOTION_SIDECAR_MAX_TEXT_BYTES", "4096"))
end

# The loopback sidecar default exists only for the local :dev workflow
# (`docker compose up -d emotion-sidecar`). Production has no default
# endpoint: the :prod block below either requires EMOTION_SIDECAR_URL or
# wires the explicit `Disabled` adapter (issue #402).
if config_env() == :dev do
  config :alethea, Alethea.AI.EmotionAnalyzer,
    base_url: System.get_env("EMOTION_SIDECAR_URL", "http://127.0.0.1:8080")
end

# Transcription slot (session recordings). WHISPER_ENABLED unset or false
# wires `Alethea.AI.Whisper.Disabled`; true requires TRANSCRIPTION_PROVIDER
# (deepgram | openai_compatible) and that provider's settings, and missing or
# invalid values fail the boot. See `Alethea.AI.Whisper.runtime_config/1` and
# docs/features/transcription-providers.md. :test keeps the Fake from
# config/test.exs.
if config_env() in [:dev, :prod] do
  for {key, value} <- Alethea.AI.Whisper.runtime_config(System.get_env()) do
    config :alethea, key, value
  end
end

# Issue #198 — the emotion analyzer is a development-only capability with
# no clinical-validity claim. Issue #402 makes its production state
# explicit: the :prod block below wires the :emotion_analyzer slot either
# to the sidecar adapter (EMOTION_ANALYZER_ENABLED=true plus its endpoint)
# or to `Alethea.AI.EmotionAnalyzer.Disabled`. Whether a deployment enables
# it is a product decision, not a default.

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

# ## Using releases
#
# If you use `mix release`, you need to explicitly enable the server
# by passing the PHX_SERVER=true when you start it:
#
#     PHX_SERVER=true bin/alethea start
#
# Alternatively, you can use `mix phx.gen.release` to generate a `bin/server`
# script that automatically sets the env var above.
if System.get_env("PHX_SERVER") do
  config :alethea, AletheaWeb.Endpoint, server: true
end

config :alethea, AletheaWeb.Endpoint,
  http: [port: String.to_integer(System.get_env("PORT", "4000"))]

database_monitoring_enabled? =
  String.downcase(System.get_env("DB_MONITORING_ENABLED", "true")) in ~w(true 1 yes y on)

config :alethea, :database_monitoring,
  enabled: database_monitoring_enabled?,
  slow_query_threshold_ms:
    String.to_integer(System.get_env("DB_SLOW_QUERY_THRESHOLD_MS", "1000")),
  pool_queue_warn_ms: String.to_integer(System.get_env("DB_POOL_QUEUE_WARN_MS", "100")),
  pool_queue_length_warn: String.to_integer(System.get_env("DB_POOL_QUEUE_LENGTH_WARN", "1")),
  query_log_max_chars: String.to_integer(System.get_env("DB_QUERY_LOG_MAX_CHARS", "4000"))

# Crisis patterns are configured directly in Alethea.Alerts.CrisisMonitor.default_patterns/0
# to avoid duplication. Override via app env only if needed for testing.

config :alethea, :crisis_support_message, """
Entiendo que estás pasando por algo muy difícil. Lo que sientes importa.
Por favor, comunícate con tu terapeuta directamente o llama a una línea de crisis:
🇦🇷 Centro de Asistencia al Suicida: 0800 345 1435 (gratuito, todo el país)
Si estás en peligro inmediato, llama al 911.
"""

if config_env() == :prod do
  # Environment readers for the production contract (issue #402). A blank
  # value counts as missing, and no error message echoes a value: these
  # variables carry credentials.
  optional_env = fn name ->
    case System.get_env(name) do
      nil -> nil
      value -> if String.trim(value) == "", do: nil, else: value
    end
  end

  # Shared secrets pasted with surrounding whitespace must still match the
  # value the sidecar compares against (it strips its own copy).
  optional_secret = fn name ->
    if value = optional_env.(name), do: String.trim(value)
  end

  required_env = fn name, hint ->
    optional_env.(name) || raise "environment variable #{name} is missing or empty. #{hint}"
  end

  positive_integer_env = fn name, default ->
    case Integer.parse(System.get_env(name, default)) do
      {value, ""} when value > 0 -> value
      _other -> raise "environment variable #{name} must be a positive integer."
    end
  end

  # Opt-in demo flags: unset or blank means false; any other value than the
  # exact literals `true` or `false` is a boot error.
  demo_flag = fn name ->
    case optional_env.(name) do
      nil -> false
      "false" -> false
      "true" -> true
      _other -> raise "environment variable #{name} must be exactly true or false."
    end
  end

  # An AI capability is never enabled or disabled by omission: the switch
  # must be present and must be exactly `true` or `false`.
  capability_switch = fn name ->
    case System.get_env(name) do
      "true" ->
        true

      "false" ->
        false

      nil ->
        raise "environment variable #{name} is missing. " <>
                "Set it explicitly to true or false."

      _other ->
        raise "environment variable #{name} must be exactly true or false."
    end
  end

  database_url =
    System.get_env("DATABASE_URL") ||
      raise """
      environment variable DATABASE_URL is missing.
      For example: ecto://USER:PASS@HOST/DATABASE
      """

  # Ecto merges the options it parses from the URL over the Repo
  # configuration, and `ssl` is one of them: `?ssl=false` would replace the
  # verified TLS setting below. The parameter is refused in any letter case
  # and with any value, so DATABASE_SSL is the only switch. The message
  # never includes the URL, which holds the password.
  database_url_parameters =
    case URI.parse(database_url).query do
      nil -> []
      query -> query |> URI.query_decoder() |> Enum.map(fn {name, _value} -> name end)
    end

  if Enum.any?(database_url_parameters, &(String.downcase(&1) == "ssl")) do
    raise "environment variable DATABASE_URL must not carry an `ssl` query parameter. " <>
            "Remove it: database TLS is controlled only by the DATABASE_SSL variable."
  end

  maybe_ipv6 = if System.get_env("ECTO_IPV6") in ~w(true 1), do: [:inet6], else: []

  # Database TLS is on by default and verified. Postgrex merges a keyword
  # `:ssl` over its own defaults (`verify: :verify_peer` plus the HTTPS
  # hostname check) and derives SNI from the hostname, so passing the OS
  # trust store is the whole configuration. Ecto passes `sslmode=` and
  # `channel_binding=` from the URL through without effect, and the `ssl`
  # parameter, the one URL option that would override this, is refused above.
  #
  # DATABASE_SSL=false is the only opt-out and exists for a local release
  # smoke test against a Postgres without TLS. Only that exact literal
  # disables it; any other value, including a typo, keeps TLS on.
  database_ssl =
    case System.get_env("DATABASE_SSL") do
      "false" -> false
      _on -> [cacerts: :public_key.cacerts_get()]
    end

  # Connect and handshake share one budget: a suspended Neon compute needs
  # a few hundred milliseconds to resume, and Neon recommends 10-15 s.
  database_connect_timeout = positive_integer_env.("DATABASE_CONNECT_TIMEOUT_MS", "15000")

  config :alethea, Alethea.Repo,
    ssl: database_ssl,
    url: database_url,
    # Neon's direct (non-pooler) host has a small connection budget and
    # every Machine opens its own pool, so the default stays small.
    pool_size: positive_integer_env.("POOL_SIZE", "5"),
    # Postgrex: TCP connect and TLS/authentication handshake timeouts.
    connect_timeout: database_connect_timeout,
    handshake_timeout: database_connect_timeout,
    # DBConnection: callers may wait up to `queue_target` for a connection
    # before the pool starts shedding load, measured over `queue_interval`.
    # The 50 ms default would drop requests while the pool reconnects after
    # a compute suspend.
    queue_target: positive_integer_env.("DATABASE_QUEUE_TARGET_MS", "2000"),
    queue_interval: positive_integer_env.("DATABASE_QUEUE_INTERVAL_MS", "10000"),
    # DBConnection: reconnect with randomized exponential backoff, capped
    # well below the 30 s default so a resumed compute is picked up quickly.
    backoff_type: :rand_exp,
    backoff_min: 500,
    backoff_max: 10_000,
    # For machines with several cores, consider starting multiple pools of `pool_size`
    # pool_count: 4,
    socket_options: maybe_ipv6

  # The secret key base is used to sign/encrypt cookies and other secrets.
  # A default value is used in config/dev.exs and config/test.exs but you
  # want to use a different value for prod and you most likely don't want
  # to check this value into version control, so we use an environment
  # variable instead.
  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  # The public host has no default: URL generation, HSTS redirects and the
  # LiveView origin check all depend on it.
  host = required_env.("PHX_HOST", "Set it to the public host name, for example app.example.org.")

  if String.contains?(host, ["/", ":"]) do
    raise "environment variable PHX_HOST must be a bare host name, without scheme, port or path."
  end

  # Extra allowed origins (for example a custom domain in front of the
  # platform host), as a comma-separated list of full origins.
  extra_origins =
    System.get_env("PHX_EXTRA_ORIGINS", "")
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))

  config :alethea, :dns_cluster_query, System.get_env("DNS_CLUSTER_QUERY")

  # The URL Telegram delivers updates to. It is only ever sent to Telegram by
  # the explicit `bin/telegram_bootstrap register-webhook` operation; booting
  # or migrating never registers it. The path is the webhook route in
  # `AletheaWeb.Router` (`Alethea.Telegram.WebhookRegistration.webhook_path/0`).
  config :alethea, :telegram_webhook_url, "https://" <> host <> "/webhooks/telegram"

  config :alethea, AletheaWeb.Endpoint,
    url: [host: host, port: 443, scheme: "https"],
    check_origin: ["https://" <> host | extra_origins],
    http: [
      # Enable IPv6 and bind on all interfaces.
      # Set it to  {0, 0, 0, 0, 0, 0, 0, 1} for local network only access.
      # See the documentation on https://hexdocs.pm/bandit/Bandit.html#t:options/0
      # for details about using IPv6 vs IPv4 and loopback vs public addresses.
      ip: {0, 0, 0, 0, 0, 0, 0, 0}
    ],
    secret_key_base: secret_key_base

  cloak_aes_key =
    System.get_env("CLOAK_AES_KEY") ||
      raise """
      environment variable CLOAK_AES_KEY is missing.
      Generate one with: mix run -e 'IO.puts(Base.encode64(:crypto.strong_rand_bytes(32)))'
      """

  config :alethea, Alethea.Encryption.Vault, aes_key: cloak_aes_key

  # ## LLM provider (issue #402)
  #
  # AI_PROVIDER selects the provider of the guided conversation chain and
  # must be set explicitly. It does not move any other chain: those keep
  # the provider they are pinned to (`:local` unless configured otherwise),
  # so clinical narrative is never rerouted to a hosted model by this
  # variable.
  ai_provider =
    case System.get_env("AI_PROVIDER") do
      "local" ->
        :local

      "cloud" ->
        :cloud

      "anthropic" ->
        :anthropic

      nil ->
        raise "environment variable AI_PROVIDER is missing. Set it explicitly to local, cloud or anthropic."

      _other ->
        raise "environment variable AI_PROVIDER has an unsupported value. " <>
                "Supported values: local, cloud, anthropic."
    end

  local_llm_base_url = optional_env.("LOCAL_LLM_BASE_URL")
  openai_api_key = optional_secret.("OPENAI_API_KEY")
  anthropic_api_key = optional_secret.("ANTHROPIC_API_KEY")
  llm_model = optional_env.("LLM_MODEL")

  if ai_provider == :local and is_nil(local_llm_base_url) do
    raise "environment variable LOCAL_LLM_BASE_URL is missing or empty. " <>
            "It is required while AI_PROVIDER=local."
  end

  if ai_provider == :cloud and is_nil(openai_api_key) do
    raise "environment variable OPENAI_API_KEY is missing or empty. " <>
            "It is required while AI_PROVIDER=cloud."
  end

  if ai_provider == :anthropic and is_nil(anthropic_api_key) do
    raise "environment variable ANTHROPIC_API_KEY is missing or empty. " <>
            "It is required while AI_PROVIDER=anthropic."
  end

  # The compiled default model is a local model name; a hosted provider
  # must name its own.
  if ai_provider in [:cloud, :anthropic] and is_nil(llm_model) do
    raise "environment variable LLM_MODEL is missing or empty. " <>
            "It is required while AI_PROVIDER=#{ai_provider}."
  end

  # Global endpoints, shared by every chain through `Alethea.AI.LLMConfig`.
  # A provider without an endpoint or key stays absent here, and
  # `LLMConfig` resolves it to "not configured" in production instead of a
  # localhost default.
  config :alethea, Alethea.AI.LLMConfig,
    local: if(local_llm_base_url, do: [endpoint_url: local_llm_base_url], else: []),
    cloud:
      [endpoint_url: optional_env.("OPENAI_BASE_URL") || "https://api.openai.com/v1"] ++
        if(openai_api_key, do: [api_key: openai_api_key], else: []),
    anthropic:
      [
        endpoint_url:
          optional_env.("ANTHROPIC_BASE_URL") || "https://api.anthropic.com/v1/messages"
      ] ++
        if(anthropic_api_key, do: [api_key: anthropic_api_key], else: [])

  config :alethea,
         Alethea.AI.Chains.GuidedConversationChain,
         [provider: ai_provider] ++ if(llm_model, do: [model: llm_model], else: [])

  # ## Synthetic demo AI profile
  #
  # DEMO_SYNTHETIC_DATA=true routes the seven non-guided text generation chains
  # to Claude with the same active model (the guided chain already follows
  # AI_PROVIDER). The three clinical chains declare a local-only
  # `supported_providers/0` contract; this profile overrides it on purpose,
  # here and only here, because the demo holds synthetic data exclusively.
  # The flag has no meaning for other providers, so that combination fails.
  demo_synthetic_data = demo_flag.("DEMO_SYNTHETIC_DATA")

  if demo_synthetic_data and ai_provider != :anthropic do
    raise "environment variable DEMO_SYNTHETIC_DATA=true requires AI_PROVIDER=anthropic."
  end

  if demo_synthetic_data do
    synthetic_demo_chains = [
      Alethea.AI.Chains.SessionSummaryChain,
      Alethea.AI.Chains.WeeklySummaryChain,
      Alethea.AI.Chains.PatternProposalChain,
      Alethea.AI.Chains.ClinicalConsultationChain,
      Alethea.AI.Chains.ClinicalHypothesisChain,
      Alethea.AI.Chains.FunctionalAnalysisDraftChain,
      Alethea.AI.Chains.TriggerPreviewChain
    ]

    Enum.each(synthetic_demo_chains, fn chain ->
      config :alethea, chain, provider: :anthropic, model: llm_model
    end)
  end

  # ## Demo admission policy
  #
  # DEMO_RESTRICTED_ACCESS restricts registration and login to the identities
  # listed in DEMO_ALLOWED_EMAILS. It must be explicitly true or false (default false).
  demo_restricted_access = demo_flag.("DEMO_RESTRICTED_ACCESS")

  demo_allowed_emails =
    case optional_env.("DEMO_ALLOWED_EMAILS") do
      nil ->
        []

      raw ->
        raw
        |> String.split(",")
        |> Enum.map(&String.trim/1)
        |> Enum.map(&String.downcase/1)
        |> Enum.reject(&(&1 == ""))
    end

  # The synthetic profile overrides the clinical chains' local-only contract,
  # which is only acceptable while admission is restricted to the testers.
  if demo_synthetic_data and not demo_restricted_access do
    raise "environment variable DEMO_SYNTHETIC_DATA=true requires DEMO_RESTRICTED_ACCESS=true."
  end

  if demo_restricted_access and demo_allowed_emails == [] do
    raise "environment variable DEMO_ALLOWED_EMAILS is missing or empty. " <>
            "It is required while DEMO_RESTRICTED_ACCESS=true."
  end

  config :alethea,
    demo_restricted_access: demo_restricted_access,
    demo_allowed_emails: demo_allowed_emails

  # The running summary (#394) is pinned to the local provider whatever
  # AI_PROVIDER says, so clinical narrative never reaches a hosted model. It
  # shares the guided model only while that chain is local too; otherwise it
  # keeps the compiled local default, never the hosted model name. Without
  # LOCAL_LLM_BASE_URL it has no endpoint and stays disabled
  # (`Alethea.Clinical.RunningSummary.enabled?/0`).
  config :alethea,
         Alethea.AI.Chains.RunningSummaryChain,
         [provider: :local] ++
           if(ai_provider == :local and llm_model, do: [model: llm_model], else: [])

  # The synthetic demo profile is the one deliberate exception to that pin:
  # it holds synthetic data only (restricted admission is enforced above), so
  # the running summary is generated by Claude and may ride along in hosted
  # replies (`Alethea.Clinical.RunningSummary.enabled?/0`).
  if demo_synthetic_data do
    config :alethea, Alethea.AI.Chains.RunningSummaryChain,
      provider: :anthropic,
      model: llm_model
  end

  config :alethea, demo_synthetic_data: demo_synthetic_data

  # ## AI capability switches (issue #402)
  #
  # Each discovery slot of `Alethea.AI` is either enabled with its endpoint
  # or wired to its `Disabled` adapter. No slot is left unset and no Fake
  # adapter is selectable here.
  if capability_switch.("EMOTION_ANALYZER_ENABLED") do
    config :alethea, :emotion_analyzer, Alethea.AI.EmotionAnalyzer

    # The deployed sidecar refuses batches without its SIDECAR_AUTH_TOKEN, so
    # a missing client token would silently drop every analysis (one attempt
    # per job). Both sides must hold the same value.
    config :alethea, Alethea.AI.EmotionAnalyzer,
      base_url:
        required_env.(
          "EMOTION_SIDECAR_URL",
          "It is required while EMOTION_ANALYZER_ENABLED=true."
        ),
      auth_token:
        String.trim(
          required_env.(
            "EMOTION_SIDECAR_AUTH_TOKEN",
            "It is required while EMOTION_ANALYZER_ENABLED=true."
          )
        )
  else
    config :alethea, :emotion_analyzer, Alethea.AI.EmotionAnalyzer.Disabled
    # Clears the loopback default compiled in from config/config.exs.
    config :alethea, Alethea.AI.EmotionAnalyzer, base_url: nil
  end

  if capability_switch.("EMBEDDINGS_ENABLED") do
    embeddings_endpoint =
      [
        endpoint_url:
          required_env.("EMBEDDINGS_BASE_URL", "It is required while EMBEDDINGS_ENABLED=true."),
        # Matches the token the Caddy proxy in deploy/embeddings checks.
        auth_token:
          String.trim(
            required_env.(
              "EMBEDDINGS_AUTH_TOKEN",
              "It is required while EMBEDDINGS_ENABLED=true."
            )
          ),
        receive_timeout: positive_integer_env.("EMBEDDINGS_RECEIVE_TIMEOUT_MS", "120000")
      ]

    # The adapter's own default model (bge-m3) applies unless overridden.
    embeddings_model =
      if model = optional_env.("EMBEDDINGS_MODEL"), do: [model: model], else: []

    config :alethea, :ai_embeddings, Alethea.AI.Embeddings.Ollama
    config :alethea, Alethea.AI.Embeddings.Ollama, embeddings_endpoint ++ embeddings_model
  else
    config :alethea, :ai_embeddings, Alethea.AI.Embeddings.Disabled
  end

  # Transcription (WHISPER_ENABLED / TRANSCRIPTION_PROVIDER) is wired by the
  # shared :dev/:prod block above `if config_env() == :prod`.

  # Reactive-trigger matching (#448, #449, #524). When enabled,
  # TRIGGER_MATCHER_PROVIDER picks the adapter: `jev` (default,
  # `Alethea.AI.TriggerMatcher.Jev`, TypeSafe System One) or `laya`
  # (`Alethea.AI.TriggerMatcher.Laya`, the own sidecar in services/laya_sidecar;
  # no patient text leaves Alethea's infrastructure). When disabled, replies
  # carry no reactive trigger.
  trigger_matcher_provider =
    case System.get_env("TRIGGER_MATCHER_PROVIDER") do
      value when value in [nil, "", "jev"] -> :jev
      "laya" -> :laya
      _other -> raise "environment variable TRIGGER_MATCHER_PROVIDER must be exactly jev or laya."
    end

  case {System.get_env("TRIGGER_MATCHER_ENABLED"), trigger_matcher_provider} do
    {value, _provider} when value in [nil, "false"] ->
      config :alethea, :trigger_matcher, Alethea.AI.TriggerMatcher.Disabled

    {"true", :laya} ->
      config :alethea, :trigger_matcher, Alethea.AI.TriggerMatcher.Laya

      # The deployed sidecar refuses requests without its SIDECAR_AUTH_TOKEN;
      # both sides must hold the same value.
      config :alethea, :laya_trigger_matcher,
        base_url:
          required_env.(
            "LAYA_SIDECAR_URL",
            "It is required while TRIGGER_MATCHER_PROVIDER=laya."
          ),
        auth_token:
          String.trim(
            required_env.(
              "LAYA_SIDECAR_AUTH_TOKEN",
              "It is required while TRIGGER_MATCHER_PROVIDER=laya."
            )
          )

      # Global threshold calibrated for the model the sidecar serves, on its
      # validation set (docs/laya/524-results.md). LAYA_TRIGGER_MATCH_BACKEND
      # must hold the same value as the sidecar's: `laya` (default, fine-tuned
      # Laya) or `reranker` (fine-tuned bge-reranker-v2-m3).
      # TRIGGER_MATCH_THRESHOLD below still overrides it.
      threshold =
        case System.get_env("LAYA_TRIGGER_MATCH_BACKEND") do
          value when value in [nil, "", "laya"] ->
            0.55

          "reranker" ->
            0.15

          _other ->
            raise "environment variable LAYA_TRIGGER_MATCH_BACKEND must be exactly laya or reranker."
        end

      config :alethea, :trigger_match_threshold, threshold

    {"true", :jev} ->
      api_key =
        optional_secret.("TYPESAFE_API_KEY") ||
          optional_secret.("JEV_API_KEY") ||
          raise "environment variable TYPESAFE_API_KEY (or JEV_API_KEY) is missing or empty. " <>
                  "It is required while TRIGGER_MATCHER_ENABLED=true."

      base_url =
        optional_env.("TYPESAFE_BASE_URL") ||
          optional_env.("JEV_BASE_URL") ||
          "https://api.typesafe.ai"

      model =
        optional_env.("TYPESAFE_MODEL") ||
          optional_env.("JEV_MODEL") ||
          "jev-latest"

      config :alethea, :trigger_matcher, Alethea.AI.TriggerMatcher.Jev

      config :alethea, :jev_trigger_matcher,
        api_key: api_key,
        base_url: base_url,
        model: model

    _other ->
      raise "environment variable TRIGGER_MATCHER_ENABLED must be exactly true or false."
  end

  if threshold_str = optional_env.("TRIGGER_MATCH_THRESHOLD") do
    case Float.parse(threshold_str) do
      {threshold, ""} when threshold >= 0.0 and threshold <= 1.0 ->
        config :alethea, :trigger_match_threshold, threshold

      _other ->
        raise "environment variable TRIGGER_MATCH_THRESHOLD must be a float between 0.0 and 1.0."
    end
  end

  if timeout_str = optional_env.("TRIGGER_MATCH_TIMEOUT_MS") do
    case Integer.parse(timeout_str) do
      {timeout_ms, ""} when timeout_ms > 0 ->
        config :alethea, :trigger_match_timeout_ms, timeout_ms

      _other ->
        raise "environment variable TRIGGER_MATCH_TIMEOUT_MS must be a positive integer."
    end
  end

  # ## SSL Support
  #
  # To get SSL working, you will need to add the `https` key
  # to your endpoint configuration:
  #
  #     config :alethea, AletheaWeb.Endpoint,
  #       https: [
  #         ...,
  #         port: 443,
  #         cipher_suite: :strong,
  #         keyfile: System.get_env("SOME_APP_SSL_KEY_PATH"),
  #         certfile: System.get_env("SOME_APP_SSL_CERT_PATH")
  #       ]
  #
  # The `cipher_suite` is set to `:strong` to support only the
  # latest and more secure SSL ciphers. This means old browsers
  # and clients may not be supported. You can set it to
  # `:compatible` for wider support.
  #
  # `:keyfile` and `:certfile` expect an absolute path to the key
  # and cert in disk or a relative path inside priv, for example
  # "priv/ssl/server.key". For all supported SSL configuration
  # options, see https://hexdocs.pm/plug/Plug.SSL.html#configure/1
  #
  # We also recommend setting `force_ssl` in your config/prod.exs,
  # ensuring no data is ever sent via http, always redirecting to https:
  #
  #     config :alethea, AletheaWeb.Endpoint,
  #       force_ssl: [hsts: true]
  #
  # Check `Plug.SSL` for all available options in `force_ssl`.
end
