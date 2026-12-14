#!/usr/bin/env bash
#
# install-client.sh — conecta a máquina do aluno ao servidor ai-memory remoto.
#
# Distribuição:
#   curl -fsSL https://raw.githubusercontent.com/giovani-junior-dev/ai-memory-installer/main/install-client.sh | bash
#
# Faz:
#   1. Instala o binário nativo do ai-memory (install.sh oficial, checksum verificado)
#      em ~/.local/lib/ai-memory + link ~/.local/bin/ai-memory. Sem Docker, sem sudo.
#   2. Persiste AI_MEMORY_SERVER_URL + AI_MEMORY_AUTH_TOKEN no shell rc
#   3. Roda install-mcp + install-hooks para cada agente escolhido
#   4. Testa a conexão com `ai-memory status`
#
# Flags:
#   --yes              não-interativo (usa env vars AI_MEMORY_SERVER_URL/AI_MEMORY_AUTH_TOKEN/AGENTS)
#   --agents a,b,c     lista de agentes (ex: claude-code,grok,codex)
#   --version X.Y.Z    versão do ai-memory (padrão: AI_MEMORY_VERSION ou a última release)
#   --dry-run          imprime o plano sem executar
#
set -euo pipefail

INSTALL_SH_URL="https://github.com/akitaonrails/ai-memory/releases/latest/download/install.sh"
BIN_DIR="${AI_MEMORY_BIN_DIR:-$HOME/.local/bin}"
LIB_DIR="${AI_MEMORY_LIB_DIR:-$HOME/.local/lib/ai-memory}"

DRY_RUN=0
ASSUME_YES=0
AGENTS="${AGENTS:-}"
VERSION="${AI_MEMORY_VERSION:-}"

log()  { printf '\033[1;34m[i]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

ask() {
  local prompt="$1" default="$2" ans
  if [ "$ASSUME_YES" = 1 ]; then printf '%s\n' "$default"; return; fi
  # curl | bash: stdin é o script, então lê do terminal.
  read -r -p "$(printf '\033[1;36m[?]\033[0m %s [%s]: ' "$prompt" "$default")" ans </dev/tty
  printf '%s\n' "${ans:-$default}"
}

detect_os() {
  case "$(uname -s)" in
    Linux|Darwin) : ;;
    MINGW*|MSYS*|CYGWIN*)
      die "Windows: instale com PowerShell (irm https://github.com/akitaonrails/ai-memory/releases/latest/download/install.ps1 | iex) ou use WSL." ;;
    *) die "OS não suportado: $(uname -s)" ;;
  esac
}

# Binário nativo = link em BIN_DIR apontando para dentro de LIB_DIR.
is_native_install() {
  local target
  [ -L "$BIN_DIR/ai-memory" ] || return 1
  target="$(readlink "$BIN_DIR/ai-memory")"
  case "$target" in "$LIB_DIR"/*) return 0 ;; *) return 1 ;; esac
}

install_binary() {
  if is_native_install; then
    log "binário nativo já instalado: $("$BIN_DIR/ai-memory" --version 2>/dev/null || echo '?')"
    if [ -n "$VERSION" ]; then
      log "reinstalando na versão pedida ($VERSION)..."
    else
      return 0
    fi
  elif [ -e "$BIN_DIR/ai-memory" ]; then
    # O install.sh oficial se recusa a sobrescrever o wrapper Docker antigo.
    local bak
    bak="$BIN_DIR/ai-memory.docker-wrapper.bak"
    warn "achei um ai-memory que não é o binário nativo (wrapper Docker?). Movendo para $bak"
    mv "$BIN_DIR/ai-memory" "$bak"
  fi

  log "instalando binário nativo ${VERSION:-(última release)} ..."
  local tmp
  tmp="$(mktemp -d)"
  curl -fsSL "$INSTALL_SH_URL" -o "$tmp/install.sh"
  AI_MEMORY_VERSION="$VERSION" AI_MEMORY_BIN_DIR="$BIN_DIR" AI_MEMORY_LIB_DIR="$LIB_DIR" sh "$tmp/install.sh"
  rm -rf "$tmp"

  case ":$PATH:" in
    *":$BIN_DIR:"*) ;;
    *) export PATH="$BIN_DIR:$PATH" ;;
  esac
  log "instalado: $(ai-memory --version)"
}

# Grava ou substitui `export VAR="valor"` no rc (não duplica, não deixa valor velho).
set_rc_var() {
  local rc="$1" name="$2" value="$3" tmp
  tmp="$(mktemp)"
  grep -v "^export ${name}=" "$rc" > "$tmp" || true
  printf 'export %s="%s"\n' "$name" "$value" >> "$tmp"
  cat "$tmp" > "$rc"
  rm -f "$tmp"
}

persist_env() {
  local server="$1" token="$2" rc wrote=0
  for rc in "$HOME/.bashrc" "$HOME/.zshrc"; do
    [ -f "$rc" ] || continue
    set_rc_var "$rc" AI_MEMORY_SERVER_URL "$server"
    set_rc_var "$rc" AI_MEMORY_AUTH_TOKEN "$token"
    case ":$PATH:" in *":$BIN_DIR:"*) ;; *)
      grep -qF "$BIN_DIR" "$rc" || printf 'export PATH="%s:$PATH"\n' "$BIN_DIR" >> "$rc" ;;
    esac
    wrote=1
  done
  [ "$wrote" = 1 ] || warn "nem ~/.bashrc nem ~/.zshrc existem: exporte AI_MEMORY_SERVER_URL e AI_MEMORY_AUTH_TOKEN você mesmo."
  log "env vars persistidas (bashrc/zshrc que existirem)."
}

connect_agents() {
  local server="$1" token="$2"
  export AI_MEMORY_SERVER_URL="$server"
  export AI_MEMORY_AUTH_TOKEN="$token"

  local list="$AGENTS"
  if [ -z "$list" ]; then
    list="$(ask 'agentes (lista separada por vírgula): claude-code,grok,codex,cursor,gemini-cli,opencode' 'claude-code')"
  fi

  local agent
  IFS=',' read -ra arr <<< "$list"
  for agent in "${arr[@]}"; do
    agent="$(printf '%s' "$agent" | xargs)"   # trim
    [ -z "$agent" ] && continue
    log "conectando agente: $agent"
    if [ "$DRY_RUN" = 0 ]; then
      ai-memory install-mcp   --client "$agent" --apply || warn "install-mcp $agent falhou"
      ai-memory install-hooks --agent  "$agent" --apply || warn "install-hooks $agent falhou"
    else
      printf '  [dry] ai-memory install-mcp --client %s --apply\n' "$agent"
      printf '  [dry] ai-memory install-hooks --agent %s --apply\n' "$agent"
    fi
  done
}

check_connection() {
  log "testando conexão com o servidor..."
  # `status` exige o token root; uma chave de usuário passa pela chamada MCP.
  if ai-memory status >/dev/null 2>&1      || ai-memory call memory_status '{"global":true}' >/dev/null 2>&1; then
    log "conexão OK."
  else
    warn "ai-memory status falhou. Confira URL e token e rode: ai-memory status"
  fi
}

main() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --yes)     ASSUME_YES=1 ;;
      --dry-run) DRY_RUN=1 ;;
      --agents)  AGENTS="${2:?--agents precisa de valor}"; shift ;;
      --version) VERSION="${2:?--version precisa de valor}"; shift ;;
      *) die "flag desconhecida: $1" ;;
    esac
    shift
  done

  detect_os

  local server token
  server="$(ask 'URL do servidor (ex: https://memory.seualuno.com)' "${AI_MEMORY_SERVER_URL:-}")"
  token="$(ask 'auth token (do resumo do install-server.sh)' "${AI_MEMORY_AUTH_TOKEN:-}")"
  [ -n "$server" ] || die "URL vazia"
  [ -n "$token" ]  || die "token vazio"
  server="${server%/}"
  server="${server%/mcp}"   # install-mcp acrescenta /mcp sozinho

  if [ "$DRY_RUN" = 1 ]; then
    log "dry-run: nada será instalado."
    printf '  instalaria binário nativo %s em %s (link em %s)\n' "${VERSION:-latest}" "$LIB_DIR" "$BIN_DIR"
    printf '  export AI_MEMORY_SERVER_URL="%s"\n' "$server"
    printf '  export AI_MEMORY_AUTH_TOKEN="***"\n'
    connect_agents "$server" "$token"
    exit 0
  fi

  install_binary
  persist_env "$server" "$token"
  connect_agents "$server" "$token"
  check_connection

  cat <<'EOF'

============================================================
  Pronto. Abra um terminal novo (carrega as env vars) e
  reinicie os agentes para os hooks valerem.
  Atualizar depois:  ai-memory upgrade
============================================================
EOF
}

main "$@"
