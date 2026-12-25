# Asks before kubectl, helm, terraform, terragrunt and talosctl change anything
# in a production context. modules/cluster-guard.nix sources this file only if
# the unmanaged pattern file below exists.
#
# cluster_guard_check holds the whole rule and never prompts, so other tools can
# reuse it: zsh -c 'source cluster-guard.zsh; cluster_guard_check "$@"' _ CMD ARGS

typeset -g CLUSTER_GUARD_CONF=${XDG_CONFIG_HOME:-$HOME/.config}/cluster-guard/production.conf

# Prints the patterns of one kind as zsh patterns, one per line. Only * and ?
# are special in the file, and case never matters.
cluster_guard_patterns() {
  emulate -L zsh -o extendedglob
  local line pattern
  [[ -r $CLUSTER_GUARD_CONF ]] || return 0
  for line in ${(f)"$(<$CLUSTER_GUARD_CONF)"}; do
    [[ $line == (#b)[[:space:]]#$1[[:space:]]##(*[^[:space:]])[[:space:]]# ]] || continue
    pattern=${match[1]/#\~\//$HOME/}
    pattern=${(b)pattern}
    pattern=${pattern//\\\*/*}
    print -r -- "(#i)${pattern//\\\?/?}"
  done
}

# cluster_guard_matches KIND VALUE
cluster_guard_matches() {
  emulate -L zsh -o extendedglob
  local pattern
  [[ -n $2 ]] || return 1
  for pattern in ${(f)"$(cluster_guard_patterns $1)"}; do
    [[ $2 == ${~pattern} ]] && return 0
    # A directory pattern covers everything below it.
    [[ $1 == dir && $2 == ${~pattern}/* ]] && return 0
  done
  return 1
}

# Splits a command line into the caller's `words` (positionals) and `opts`.
# Everything after -- belongs to another program.
cluster_guard_parse() {
  emulate -L zsh -o extendedglob
  local tool=$1 arg name
  local -a takes_value
  shift
  case $tool in
    kubectl)
      takes_value=(
        as as-group as-uid as-user-extra cache-dir certificate-authority
        client-certificate client-key cluster context kubeconfig kuberc
        log-flush-frequency n namespace password profile profile-output
        proxy-url request-timeout s server tls-server-name token user username
        v vmodule
      )
      ;;
    helm)
      takes_value=(
        burst-limit color colour content-cache kube-apiserver kube-as-group
        kube-as-user kube-ca-file kube-context kube-tls-server-name kube-token
        kubeconfig n namespace qps registry-config repository-cache
        repository-config
      )
      ;;
    talosctl) takes_value=(cluster context e endpoints n nodes siderov1-keys-dir talosconfig) ;;
    terragrunt) takes_value=(working-dir) ;;
  esac

  while (( $# )); do
    arg=$1
    shift
    case $arg in
      --) break ;;
      # Short flags in one word: -nshop, -n=shop, -itn shop.
      -[itwARq]#n*)
        if [[ $tool == (kubectl|helm|talosctl) ]]; then
          arg=${${arg#*n}#=}
          if [[ -z $arg ]] && (( $# )); then
            arg=$1
            shift
          fi
          opts[n]=$arg
        fi
        ;;
      -*=*) opts[${${arg%%=*}##-##}]=${arg#*=} ;;
      -?*)
        name=${arg##-##}
        if (( ${takes_value[(Ie)$name]} && $# )); then
          opts[$name]=$1
          shift
        else
          opts[$name]=true
        fi
        ;;
      *) words+=("$arg") ;;
    esac
  done
}

# Succeeds if the command only reads or only touches local files. Unknown
# subcommands and plugins count as changing something. terragrunt is the
# exception: it passes commands on in too many forms, so there the changing
# words are listed.
cluster_guard_reads() {
  emulate -L zsh -o extendedglob
  local tool=$1
  shift

  (( ${+opts[h]} || ${+opts[help]} )) && return 0

  if [[ $tool == terragrunt ]]; then
    local all=" ${(j: :)@} "
    [[ $all != *' '(apply|destroy|import|taint|untaint|refresh|force-unlock|test)' '* &&
      $all != *' state '(*' '|)(mv|rm|push|replace-provider)' '* &&
      $all != *' workspace '(*' '|)(new|delete)' '* &&
      $all != *' backend '(*' '|)(bootstrap|delete|migrate)' '* ]]
    return
  fi

  # Only a version or usage text.
  (( $#words )) || return 0
  # What the generated shell completions call.
  [[ $words[1] == __complete* ]] && return 0
  if [[ $tool != terraform && ${opts[dry-run]:-none} != (none|false) ]]; then
    return 0
  fi

  case "$tool ${words[1]} ${words[2]-}" in
    kubectl' '(get|describe|logs|top|events|explain|diff|wait|version|help|options|completion)' '*) ;;
    kubectl' '(api-resources|api-versions|cluster-info|config|kuberc|kustomize|plugin|port-forward|proxy)' '*) ;;
    'kubectl auth '(can-i|whoami|)) ;;
    'kubectl rollout '(status|history|)) ;;
    'kubectl apply view-last-applied') ;;

    helm' '(list|ls|get|status|history|hist|show|inspect|search|template|lint|diff|env|version|help|completion)' '*) ;;
    helm' '(create|dependency|dependencies|dep|package|plugin|pull|fetch|push|registry|repo|verify)' '*) ;;

    terraform' '(init|validate|plan|show|output|console|fmt|get|graph|query|version|providers|modules|metadata|login|logout)' '*) ;;
    'terraform state '(list|show|pull|identities|)) ;;
    'terraform workspace '(list|show|select|)) ;;

    talosctl' '(get|list|ls|read|copy|cp|logs|dmesg|dashboard|events|health|inspect|version|support|pcap)' '*) ;;
    talosctl' '(containers|processes|stats|memory|mounts|netstat|cgroups|usage|time|kubeconfig|config)' '*) ;;
    # Offline work and clusters on this machine.
    talosctl' '(gen|inject|machineconfig|mc|validate|cluster|completion|help)' '*) ;;
    'talosctl etcd '(members|status|snapshot|)) ;;
    'talosctl etcd alarm') [[ ${words[3]:-list} == list ]] ;;
    'talosctl image '(list|ls|k8s-bundle|talos-bundle|cache-*|)) ;;
    'talosctl service '*) [[ ${words[3]:-status} == status ]] ;;
    *) return 1 ;;
  esac
}

# cluster_guard_check TOOL ARGS...: succeeds and prints the target if the
# command may change a production context. Fails without output otherwise.
cluster_guard_check() {
  emulate -L zsh -o extendedglob
  local tool=$1 context namespace dir workspace line
  local -a words info found
  local -A opts
  shift

  cluster_guard_parse $tool "$@"
  cluster_guard_reads $tool "$@" && return 1
  [[ -r $CLUSTER_GUARD_CONF ]] || return 1

  # A typo would otherwise switch the protection off unnoticed.
  for line in ${(f)"$(<$CLUSTER_GUARD_CONF)"}; do
    [[ $line == [[:space:]]#(\#*|) ||
      $line == [[:space:]]#(kube|talos|workspace|dir)[[:space:]]##[^[:space:]]* ]] ||
      print -ru2 -- "cluster-guard: ignoring this line in $CLUSTER_GUARD_CONF: $line"
  done

  if [[ $tool == talosctl ]]; then
    context=${opts[context]-}
    if [[ -z $context ]]; then
      local -x TALOSCONFIG=${opts[talosconfig]:-${TALOSCONFIG-}}
      [[ -n $TALOSCONFIG ]] || unset TALOSCONFIG
      line=$(command talosctl config info --output json 2>/dev/null)
      [[ $line == (#b)*'"context": "'([^\"]#)'"'* ]] && context=$match[1]
    fi
    cluster_guard_matches talos "$context" || return 1
    print -r -- "Talos context: $context"
    print -r -- "Nodes: ${opts[n]:-${opts[nodes]:-from the talosconfig}}"
    return 0
  fi

  # kubectl resolves KUBECONFIG, which kubeswitch sets per shell, by itself.
  local -a kube_flags
  case $tool in
    kubectl) context=${opts[context]-} ;;
    helm) context=${opts[kube-context]:-${HELM_KUBECONTEXT-}} ;;
  esac
  [[ -n $context ]] && kube_flags+=(--context=$context)
  [[ $tool == (kubectl|helm) && -n ${opts[kubeconfig]-} ]] &&
    kube_flags+=(--kubeconfig=${opts[kubeconfig]})
  info=("${(@f)$(command kubectl config view --minify $kube_flags \
    -o 'jsonpath={.current-context}{"\n"}{.contexts[0].context.namespace}' 2>/dev/null)}")
  : ${context:=${info[1]-}}
  namespace=${info[2]:-default}

  if [[ $tool == (kubectl|helm) ]]; then
    cluster_guard_matches kube "$context" || return 1
    [[ $tool == helm ]] && namespace=${HELM_NAMESPACE:-$namespace}
    namespace=${opts[n]:-${opts[namespace]:-$namespace}}
    (( ${+opts[A]} || ${+opts[all-namespaces]} )) && namespace='all namespaces'
    print -r -- "Context: $context"
    print -r -- "Namespace: $namespace"
    return 0
  fi

  # terraform and terragrunt: the providers decide what they talk to, so any
  # hint of production counts.
  dir=$PWD
  [[ $tool == terraform ]] && dir=${opts[chdir]:-$dir}
  [[ $tool == terragrunt ]] && dir=${opts[working-dir]:-${TG_WORKING_DIR:-$dir}}
  [[ $dir == /* ]] || dir=$PWD/$dir
  workspace=${TF_WORKSPACE-}
  if [[ -z $workspace ]]; then
    line=${TF_DATA_DIR:-.terraform}
    [[ $line == /* ]] || line=$dir/$line
    [[ -r $line/environment ]] && workspace=$(<$line/environment)
  fi
  cluster_guard_matches kube "$context" && found+=("Kubernetes context: $context" "Namespace: $namespace")
  cluster_guard_matches workspace "$workspace" && found+=("Workspace: $workspace")
  { cluster_guard_matches dir "${dir:a}" || cluster_guard_matches dir "${dir:A}" } &&
    found+=("Directory: ${dir:a}")
  (( $#found )) || return 1
  print -rl -- $found
}

# Succeeds if the command may run. The question goes to the terminal, so stdin
# and stdout stay free for pipes.
cluster_guard_confirm() {
  emulate -L zsh
  local target answer
  target=$(cluster_guard_check "$@") || return 0
  {
    print -rP -- '%F{red}%BProduction:%b%f '"${${(j: :)${(q-)@}}//\%/%%}"
    print -rl -- "  "${(f)^target}
    print -n -- 'Run it? [y/N] '
  } >/dev/tty
  read -r answer </dev/tty
  [[ ${(L)answer} == (y|yes|j|ja) ]] && return 0
  print -ru2 -- "cluster-guard: not run. 'command $1 ...' skips this question."
  return 1
}

# Only an interactive shell asks, and never while completing.
cluster_guard_run() {
  if [[ -o interactive && -z ${WIDGET-} ]]; then
    cluster_guard_confirm "$@" || return 1
  fi
  command "$@"
}

# Literal names instead of $0, which is not the function name when bash-style
# completion calls these under `emulate sh`.
kubectl() { cluster_guard_run kubectl "$@" }
helm() { cluster_guard_run helm "$@" }
terraform() { cluster_guard_run terraform "$@" }
terragrunt() { cluster_guard_run terragrunt "$@" }
talosctl() { cluster_guard_run talosctl "$@" }

# Show matching contexts and workspaces in red. powerlevel10k reads these at the
# first prompt and takes the first match.
() {
  emulate -L zsh
  local kind prefix pattern
  local -a classes
  for kind prefix in kube KUBECONTEXT workspace TERRAFORM; do
    prefix=POWERLEVEL9K_$prefix
    [[ -v ${prefix}_CLASSES ]] || continue
    classes=()
    for pattern in ${(f)"$(cluster_guard_patterns $kind)"}; do
      # The kubecontext segment appends /namespace unless it is the default.
      classes+=("$pattern" PRODUCTION)
      [[ $kind == kube ]] && classes+=("$pattern/*" PRODUCTION)
    done
    set -A ${prefix}_CLASSES $classes "${(@P)${:-${prefix}_CLASSES}}"
    typeset -g ${prefix}_PRODUCTION_FOREGROUND=15 ${prefix}_PRODUCTION_BACKGROUND=1
  done
  # terraform and terragrunt may use the current context too.
  [[ -n ${POWERLEVEL9K_KUBECONTEXT_SHOW_ON_COMMAND-} ]] &&
    POWERLEVEL9K_KUBECONTEXT_SHOW_ON_COMMAND+='|terraform|terragrunt'
}
