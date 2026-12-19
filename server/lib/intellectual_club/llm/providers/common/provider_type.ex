defmodule IntellectualClub.Llm.Providers.Common.ProviderType do
  @moduledoc """
  Behaviour for self-contained LLM provider type packages.
  """

  alias IntellectualClub.Generation.RuntimeTrace

  @type request_snapshot :: %{
          required(:model_input) => list(),
          required(:system_prompt) => String.t(),
          optional(:history_length) => integer() | nil
        }

  @type initial_request_result :: %{
          required(:raw_request) => map(),
          required(:request_snapshot) => request_snapshot()
        }

  @type followup_request_result :: %{
          required(:runtime_step) => RuntimeTrace.Step.t(),
          required(:raw_request) => map(),
          required(:request_snapshot) => request_snapshot()
        }

  @type auth_method_metadata :: %{
          required(:value) => String.t(),
          required(:label) => String.t(),
          optional(:credential) => String.t() | nil,
          optional(:required) => boolean()
        }

  @type metadata :: %{
          required(:type) => String.t(),
          required(:label) => String.t(),
          required(:default_auth_method) => String.t(),
          required(:auth_methods) => [auth_method_metadata()],
          required(:base_url_options) => [String.t()],
          optional(:base_url_hints) => %{String.t() => String.t()},
          required(:default_base_url) => String.t() | nil,
          required(:supports_model_discovery) => boolean(),
          optional(:supports_audio_input) => boolean(),
          required(:supports_hosted_web_search) => boolean(),
          optional(:selectable) => boolean()
        }

  @type model_option :: %{
          required(:id) => String.t(),
          required(:label) => String.t(),
          required(:context_length) => integer() | nil,
          required(:supports_image_input) => boolean() | nil,
          optional(:supports_audio_input) => boolean() | nil
        }

  @type reasoning_effort :: :none | :minimal | :low | :medium | :high | :xhigh | :max

  @type standard_parameter_settings :: %{
          required(:temperature) => number() | nil,
          required(:reasoning_effort) => reasoning_effort() | nil,
          required(:web_search_enabled) => boolean()
        }

  @type request_image_reference :: %{
          required(:marker) => map(),
          optional(:modality) => :image | :audio,
          optional(:path) => [String.t() | non_neg_integer()],
          required(:encoding) => String.t(),
          required(:mime_type) => term(),
          required(:format_key) => term(),
          required(:format) => (binary(), String.t() -> binary())
        }

  @type request_image_change ::
          :keep
          | {:marker, map(), String.t()}
          | {:wire, binary(), String.t()}
          | {:omit, String.t()}

  @type request_image_mapper ::
          (request_image_reference(), term() -> {request_image_change(), term()})

  @doc """
  Maps compact media references only at this provider's supported media paths.
  The original callback name is retained for existing image-only providers.
  Each built-in adapter reports the modality and the path to the containing
  native block, including zero-based indexes into this specific request.

  The mapper receives the inner file marker, expected encoding ("data_url" or
  "base64"), native MIME field, and a stable format key plus formatter accepting
  already-base64-encoded bytes and MIME. Format keys must identify identical wire
  formatting across providers that share a hydration cache.

  Implementations own traversal, native field updates and omission text blocks.
  Legacy inline media and opaque user/tool JSON must remain untouched. A marker
  change supplies the complete new inner marker and corrected native MIME; a
  wire change supplies the already formatted media value and native MIME.
  """
  @callback map_request_images(map(), term(), request_image_mapper()) :: {map(), term()}

  @callback type() :: String.t()
  @callback label() :: String.t()
  @callback metadata() :: metadata()
  @callback validate_provider(map(), keyword()) :: :ok | {:error, keyword(String.t())}
  @callback list_models(map()) :: {:ok, [model_option()]} | {:error, String.t()}

  @callback supports_cache_control?() :: boolean()
  @callback apply_standard_parameters(map(), standard_parameter_settings()) :: map()
  @callback build_initial_request(map()) :: initial_request_result()
  @callback build_followup_request(map()) :: followup_request_result()
  @callback inject_steering(map(), list(), map()) :: initial_request_result()
  @doc """
  Finalizes a string-keyed logical request before persistence, without I/O or credentials.

  Common.PreparedRequest owns key normalization; implementations receive normalized keys.

  Implementations must be deterministic and idempotent for the same context.
  Stream senders must not repeat preparation or replace the persisted request.
  """
  @callback prepare_request(map(), map()) :: map()
  @callback request_snapshot(map()) :: request_snapshot()
  @callback stream_generate(map(), (term() -> any())) :: :ok

  @callback start_session(map()) :: {:ok, term()} | :ignore | {:error, term()}
  @callback stop_session(term()) :: :ok

  @optional_callbacks prepare_request: 2, start_session: 1, stop_session: 1
end
