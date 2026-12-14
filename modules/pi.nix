{
  config,
  lib,
  pkgs,
  ...
}:

let
  agentDir = "${config.home.homeDirectory}/.pi/agent";

  # Ollama on the NAS at home (LAN only, no authentication). The model is the
  # Qwen4-35B-A3B alias of the llm stack, built with a 128K context and a
  # 32768-token output limit (thinking included).
  provider = "nas";
  model = "qwen4-open:35b-a3b-q4_k_m";
in
{
  home = {
    packages = [ pkgs.pi-coding-agent ];

    # pi only reads models.json, so it can be a store link. Ollama ignores the
    # API key, but pi requires one. Ollama's OpenAI endpoint takes
    # reasoning_effort none, low, medium, high, xhigh and max for Qwen4; without
    # one it thinks at high, so pi's "off" has to send "none".
    file.".pi/agent/models.json".text = builtins.toJSON {
      providers.${provider} = {
        baseUrl = "http://nas.mklug.at:11434/v1";
        api = "openai-completions";
        apiKey = "ollama";
        models = [
          {
            id = model;
            name = "Qwen4 35B-A3B (NAS)";
            reasoning = true;
            thinkingLevelMap = {
              off = "none";
              minimal = null;
            };
            input = [
              "text"
              "image"
            ];
            contextWindow = 131072;
            maxTokens = 32768;
          }
        ];
      };

      # The same model on this Mac through `qwen4 start` (modules/local-llm.nix;
      # macOS only, the provider just fails to connect elsewhere). llama.cpp's
      # Qwen4 template takes reasoning_effort none, low, high and xhigh and
      # rejects medium and max with a 400, so pi does not offer them.
      providers.local = {
        baseUrl = "http://127.0.0.1:8099/v1";
        api = "openai-completions";
        apiKey = "llama.cpp";
        models = [
          {
            id = "qwen4";
            name = "Qwen4 35B-A3B (lokal, llama.cpp)";
            reasoning = true;
            thinkingLevelMap = {
              off = "none";
              minimal = null;
              medium = null;
            };
            input = [
              "text"
              "image"
            ];
            contextWindow = 131072;
            maxTokens = 32768;
          }
        ];
      };
    };

    # pi writes settings.json itself (/model, /settings), so it stays mutable.
    # Activation only fills in the default model where none is set yet.
    activation.piDefaultModel = lib.hm.dag.entryAfter [ "linkGeneration" ] ''
      pi_settings="${agentDir}/settings.json"
      pi_defaults='{"defaultProvider":"${provider}","defaultModel":"${model}","defaultThinkingLevel":"medium"}'

      if [[ -L "$pi_settings" ]]; then
        warnEcho "$pi_settings is a symlink; not setting the default model"
      elif [[ ! -e "$pi_settings" ]]; then
        if [[ -v DRY_RUN ]]; then
          verboseEcho "Would create $pi_settings"
        else
          run mkdir -p "${agentDir}"
          printf '%s\n' "$pi_defaults" | ${pkgs.jq}/bin/jq . > "$pi_settings"
        fi
      elif ! ${pkgs.jq}/bin/jq empty "$pi_settings" 2>/dev/null; then
        warnEcho "Cannot parse $pi_settings; set the default model by hand"
      elif ! ${pkgs.jq}/bin/jq -e 'has("defaultModel")' "$pi_settings" >/dev/null; then
        if [[ -v DRY_RUN ]]; then
          verboseEcho "Would set the default model in $pi_settings"
        else
          pi_settings_tmp=$(mktemp "${agentDir}/.settings.json.XXXXXX")
          ${pkgs.jq}/bin/jq --argjson d "$pi_defaults" '$d + .' "$pi_settings" > "$pi_settings_tmp"
          mv -f "$pi_settings_tmp" "$pi_settings"
        fi
      fi
    '';
  };
}
