# Machine-specific or private settings belong in ~/.zshrc.local (sourced last).

# ── PATH (before oh-my-zsh: its plugins skip tools they can't find) ───────
export GOPATH="$HOME/go"
typeset -U path PATH
path=(
  "$HOME/.local/bin"
  "$HOME/Documents/sh"
  "$HOME/Documents/bin"
  "${KREW_ROOT:-$HOME/.krew}/bin"
  "$HOME/.npm-global/bin"
  "$GOPATH/bin"
  $path
)

# ── env ───────────────────────────────────────────────────────────────────
# tmux and screen set their own TERM; overriding it there breaks rendering
[[ "$TERM" == (tmux|screen)* ]] || export TERM=xterm-256color
export COLORTERM=truecolor
export EDITOR=vim
export GPG_TTY=$TTY
unset SSH_ASKPASS
# Steam / Proton / Wine: prefix lives in ~/proton, Steam client in ~/.steam/steam
if [[ -d "$HOME/.steam/steam" ]]; then
  [[ -d "$HOME/proton" ]] || mkdir -p "$HOME/proton"
  export STEAM_COMPAT_DATA_PATH="$HOME/proton"
  export STEAM_COMPAT_CLIENT_INSTALL_PATH="$HOME/.steam/steam"
fi
export WINEPREFIX="$HOME/.wine"

# ── oh-my-zsh ─────────────────────────────────────────────────────────────
export ZSH="$HOME/.oh-my-zsh"
ZSH_THEME="agnoster"
# the helm plugin also loads (and caches) helm's completion
plugins=(
  git
  kubectl
  kube-ps1
  helm
  fzf
  colored-man-pages
  terraform
)
# optional extras, installed by setup.sh; syntax highlighting has to be last
for _p in zsh-autosuggestions zsh-syntax-highlighting; do
  [[ -d "${ZSH_CUSTOM:-$ZSH/custom}/plugins/$_p" ]] && plugins+=($_p)
done
unset _p
[[ -f "$ZSH/oh-my-zsh.sh" ]] && source "$ZSH/oh-my-zsh.sh"

# ── history (oh-my-zsh only keeps 10k lines on disk) ──────────────────────
HISTSIZE=200000
SAVEHIST=100000
setopt hist_find_no_dups hist_reduce_blanks

# ── completions (skip silently when the tool is missing) ──────────────────
# _load_completion <tool> <generator command...>
# Source the tool's completion script, generating it only once. These are thin
# stubs that ask the binary for candidates, so they stay valid across upgrades.
_load_completion() {
  (( $+commands[$1] && $+functions[compdef] )) || return 0
  local dir="${ZSH_CACHE_DIR:-$HOME/.cache/zsh}/completions"
  local file="$dir/_$1"
  shift
  if [[ ! -s "$file" ]]; then
    mkdir -p "$dir"
    "$@" > "$file.$$" 2>/dev/null && mv -f "$file.$$" "$file" || { rm -f "$file.$$"; return 0; }
  fi
  source "$file"
}
# loaded here, not autoloaded: the script runs `compdef _kubectl kubectl`, which
# would otherwise replace _k_dispatch (below) on the first completion
_load_completion kubectl kubectl completion zsh
_load_completion docker docker completion zsh
_load_completion argocd argocd completion zsh

# ── argocd helpers ────────────────────────────────────────────────────────
if (( $+commands[argocd] && $+commands[kubectl] )); then
  # run argocd in core mode against the `argocd` namespace, without touching
  # the user's current kubectl context
  kargo() {
    local tmpcfg
    tmpcfg=$(mktemp) || return
    # the copy holds credentials: `always` removes it even on Ctrl-C
    {
      kubectl config view --raw --minify --flatten > "$tmpcfg" || return
      KUBECONFIG="$tmpcfg" kubectl config set-context --current --namespace=argocd >/dev/null || return
      KUBECONFIG="$tmpcfg" command argocd --core "$@"
    } always {
      rm -f "$tmpcfg"
    }
  }

  # argocd CLI lacks dynamic completion for app names / revisions — add it.
  zmodload -F zsh/datetime b:EPOCHSECONDS 2>/dev/null
  typeset -g _argocd_apps_cache _argocd_apps_cache_ctx _argocd_apps_cache_ts=0

  _argocd_app_names() {
    local ctx="$(kubectl config current-context 2>/dev/null)"
    if (( ${EPOCHSECONDS:-0} - _argocd_apps_cache_ts > 30 )) ||
       [[ -z "$_argocd_apps_cache" || "$ctx" != "$_argocd_apps_cache_ctx" ]]; then
      _argocd_apps_cache="$(kargo app list -o name 2>/dev/null)"
      _argocd_apps_cache_ts=${EPOCHSECONDS:-0}
      _argocd_apps_cache_ctx="$ctx"
    fi
    local -a apps
    apps=(${(f)_argocd_apps_cache})
    apps=(${apps#*/})
    (( ${#apps} > 0 )) && _describe 'argocd app' apps
  }

  _argocd_revisions() {
    local app="" i
    for (( i = 2; i <= $#words; i++ )); do
      if [[ "${words[i]}" == "app" ]]; then
        app="${words[i+2]:-}"
        break
      fi
    done
    [[ -z "$app" || "$app" == -* ]] && return
    local -a rev_desc
    local line sha
    while IFS= read -r line; do
      if [[ "$line" =~ '\(([a-f0-9]+)\)[[:space:]]*$' ]]; then
        sha="${match[1]}"
        rev_desc=("${sha}:${line## #}" $rev_desc)
      fi
    done < <(kargo app history "$app" 2>/dev/null)
    (( ${#rev_desc} > 0 )) && _describe -V 'revision' rev_desc
  }

  _argocd_smart() {
    local prev="${words[CURRENT-1]:-}"
    case "$prev" in
      --revision|-r|--source-revisions)
        _argocd_revisions
        return
        ;;
    esac
    local i app_idx=0 verb=""
    for (( i = 2; i <= $#words; i++ )); do
      if [[ "${words[i]}" == "app" ]]; then
        app_idx=$i
        verb="${words[i+1]:-}"
        break
      fi
    done
    if (( app_idx > 0 && CURRENT == app_idx + 2 )); then
      case "$verb" in
        sync|get|diff|logs|delete|wait|history|rollback|manifests|resources|set|patch|edit|terminate-op|actions)
          _argocd_app_names
          return
          ;;
      esac
    fi
    _argocd
  }
  compdef _argocd_smart argocd 2>/dev/null
  compdef _argocd_smart kargo  2>/dev/null
fi

# ── kubectl plugin completion (krew and friends) ──────────────────────────
if (( $+commands[kubectl] && $+functions[compdef] )); then
  # complete as if the line were `<args...> <current word>`; _kubectl runs
  # `<first word> __complete ...`, so this works for any cobra-based binary
  _k_complete_as() {
    local cur="$PREFIX"
    local -a words=("$@" "$cur")
    local CURRENT=$#words
    _kubectl
  }

  _k_node_shell() {
    _arguments -S \
      '(-n --namespace)'{-n,--namespace}'[namespace for the pod]:namespace: _k_complete_as kubectl get namespaces' \
      '--context[kubeconfig context]:context: _k_complete_as kubectl config use-context' \
      '--kubeconfig[kubeconfig file]:file:_files' \
      '(-m --mount)'{-m,--mount}'[mount a PVC at /opt-pvc]:pvc: _k_complete_as kubectl get pvc' \
      '-x[mount the host root at /host instead of entering it]' \
      '--image[container image]:image:' \
      '--no-'{ipc,mount,pid,net,uts}'[do not enter this host namespace]' \
      '(-)'{-v,--version}'[show version]' \
      '1:node: _k_complete_as kubectl get nodes'
  }

  _k_socks5_proxy() {
    _arguments \
      '(-n --namespace)'{-n,--namespace}'[namespace for the proxy pod]:namespace: _k_complete_as kubectl get namespaces' \
      '(-p --port)'{-p,--port}'[local port (default 1080)]:port:' \
      '(-N --name)'{-N,--name}'[proxy pod name]:name:' \
      '(-i --image)'{-i,--image}'[proxy image]:image:' \
      '--proxy-user[SOCKS5 username]:user:' \
      '--proxy-password[SOCKS5 password]:password:' \
      '--skip-cleanup-proxy[keep the pod on exit]' \
      '(-)'{-h,--help}'[show help]'
  }

  _k_dispatch() {
    local plugin="${words[2]:-}" bin
    if (( CURRENT > 2 )); then
      case "$plugin" in
        argocd)
          if (( $+functions[_argocd_smart] )); then
            shift words
            (( CURRENT-- ))
            _normal
            return
          fi
          ;;
        argo)
          if [[ "${words[3]:-}" == "rollouts" ]] && (( CURRENT > 3 && $+commands[kubectl-argo-rollouts] )); then
            words=(kubectl-argo-rollouts "${(@)words[4,-1]}")
            (( CURRENT -= 2 ))
            _kubectl
            return
          fi
          ;;
        cnpg|oidc-login|stern)
          bin="kubectl-${plugin//-/_}"
          if (( $+commands[$bin] )); then
            words=("$bin" "${(@)words[3,-1]}")
            (( CURRENT-- ))
            _kubectl
            return
          fi
          ;;
        ctx)
          (( CURRENT == 3 )) && _k_complete_as kubectl config use-context
          return
          ;;
        ns)
          (( CURRENT == 3 )) && _k_complete_as kubectl get namespaces
          return
          ;;
        node-shell|socks5-proxy)
          shift words
          (( CURRENT-- ))
          "_k_${plugin//-/_}"
          return
          ;;
      esac
    fi
    _kubectl
  }
  compdef _k_dispatch kubectl
  (( $+commands[kubectl-argo-rollouts] )) && compdef _kubectl kubectl-argo-rollouts
fi

# ── prompt extras ─────────────────────────────────────────────────────────
# fallback for oh-my-zsh versions without the kube-ps1 plugin
(( $+functions[kube_ps1] )) || [[ ! -f ~/.kube-ps1/kube-ps1.sh ]] || source ~/.kube-ps1/kube-ps1.sh

# production contexts in red, everything else in green; to mark more contexts,
# set KUBE_PROD_PATTERN (a zsh pattern) in ~/.zshrc.local
KUBE_PROD_PATTERN='(*[-_/.]|)(prod|production)([-_/.]*|)'
_kube_ps1_ctx_color() {
  [[ "$1" == ${~KUBE_PROD_PATTERN} ]] && print red || print green
}
KUBE_PS1_CTX_COLOR_FUNCTION=_kube_ps1_ctx_color

proxy_prompt_info() {
  local http="${HTTP_PROXY:-${http_proxy:-}}"
  local https="${HTTPS_PROXY:-${https_proxy:-}}"
  [[ -z "$http$https" ]] && return
  local port="?" mark=""
  # only ever show the port: proxy URLs can contain credentials
  [[ "${http:-$https}" =~ ':([0-9]+)/?$' ]] && port="${match[1]}"
  [[ -n "$http" && -n "$https" ]] && mark="*"
  print -rn -- "%F{yellow}PROXY: ${port}${mark}%f"
}

_kube_ps1_seg() { (( $+functions[kube_ps1] )) && kube_ps1; }
RPROMPT='$(_kube_ps1_seg) $(proxy_prompt_info)'

# ── aliases ───────────────────────────────────────────────────────────────
alias vi='vim'
[[ -f "$HOME/.env/bin/activate" ]] && alias myenv='source "$HOME/.env/bin/activate"'
alias k=kubectl
alias kns='kubectl ns'
alias kctx='kubectl ctx'
alias kpg='kubectl cnpg'
alias knode='kubectl node-shell'
alias kstern='kubectl stern'
[[ -x "$HOME/.steam/steam/steamapps/common/Proton - Experimental/proton" ]] && \
  alias proton="$HOME/.steam/steam/steamapps/common/Proton\ -\ Experimental/proton"
alias import_nvidia="export __NV_PRIME_RENDER_OFFLOAD=1; export __GLX_VENDOR_LIBRARY_NAME=nvidia;"

# ── nvm (lazy: sourcing nvm.sh on every start is slow) ─────
export NVM_DIR="$HOME/.nvm"
if [[ -s "$NVM_DIR/nvm.sh" ]]; then
  _nvm_init() {
    # follow the alias chain, e.g. default -> lts/* -> lts/<name> -> v1.2.3
    local v=default hops=0
    while [[ -r "$NVM_DIR/alias/$v" ]] && (( hops++ < 5 )); do
      v="$(<"$NVM_DIR/alias/$v")"
    done
    local -a found=("$NVM_DIR"/versions/node/v${v#v}(|.*)/bin(N/nOn))
    if (( $#found )); then
      export NVM_BIN="$found[1]"
      path=("$NVM_BIN" $path)
      nvm() {
        unfunction nvm
        source "$NVM_DIR/nvm.sh" --no-use
        [[ -s "$NVM_DIR/bash_completion" ]] && source "$NVM_DIR/bash_completion"
        nvm "$@"
      }
    else
      source "$NVM_DIR/nvm.sh"   # default alias we can't resolve: let nvm do it
    fi
  }
  _nvm_init
  unfunction _nvm_init
fi

# ── local overrides ───────────────────────────────────────────────────────
if [[ -f "$HOME/.zshrc.local" ]]; then
  source "$HOME/.zshrc.local"
fi
