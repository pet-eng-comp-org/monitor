#!/usr/bin/env bash
# Testes do monitoramento de stacks git-ops em vm/monitor-vm.sh.
set -euo pipefail

RAIZ=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT="$RAIZ/vm/monitor-vm.sh"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

BIN="$TMP/bin"
mkdir -p "$BIN"

# Stubs para rodar monitor-vm.sh fora da VM, sem tocar Docker, rede ou syslog.
cat > "$BIN/docker" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  run)
    # Localiza o volume montado em /seg (-v HOST:/seg) e o destino (-o /seg/arq).
    seg_host=""
    out_file=""
    url=""
    while [ $# -gt 0 ]; do
      case "$1" in
        -v) seg_host="${2%%:*}"; shift 2 ;;
        -o) out_file="$2"; shift 2 ;;
        http://*|https://*) url="$1"; shift ;;
        *) shift ;;
      esac
    done
    case "$url" in
      https://localhost:9443/api/status)
        exit 0
        ;;
      https://docker.pet.inf.ufes.br:9443/)
        printf '403\nExpire date: Jan 1 00:00:00 2099 GMT\n'
        exit 0
        ;;
      https://localhost:9443/api/stacks)
        cp "$TEST_STACKS_JSON" "$seg_host/$(basename "$out_file")"
        exit 0
        ;;
      https://localhost:9443/api/system/version)
        printf '{"UpdateAvailable":false,"ServerVersion":"2.45.3"}\n' > "$seg_host/$(basename "$out_file")"
        exit 0
        ;;
    esac
    exit 0
    ;;
  inspect)
    if [ "${2:-}" = "traefik" ]; then
      echo "172.18.0.2"
      exit 0
    fi
    # Containers da stack ativa de teste (Status == 1).
    if [ -n "${TEST_RUNNING_IMAGES:-}" ]; then
      printf '%s\n' "$TEST_RUNNING_IMAGES"
    fi
    exit 0
    ;;
  ps)
    if [[ "$*" == *"com.docker.compose.project=app-ativo"* ]] && [ -n "${TEST_RUNNING_IMAGES:-}" ]; then
      echo "cid-app-ativo"
    fi
    exit 0
    ;;
esac
exit 0
EOF

cat > "$BIN/curl" <<'EOF'
#!/usr/bin/env bash
out_file=""
header_file=""
write_out=""
title=""
body=""
url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out_file="$2"; shift 2 ;;
    -D) header_file="$2"; shift 2 ;;
    -w) write_out="$2"; shift 2 ;;
    -H)
      case "$2" in
        Title:*) title="${2#Title: }" ;;
      esac
      shift 2
      ;;
    -d) body="$2"; shift 2 ;;
    http://*|https://*) url="$1"; shift ;;
    *) shift ;;
  esac
done
case "$url" in
  https://ntfy.sh/*)
    printf 'TITLE=%s\nBODY=%s\n---\n' "$title" "$body" >> "$TEST_NTFY_LOG"
    exit 0
    ;;
  https://api.github.com/repos/*/commits/*)
    printf '%s' "${TEST_GH_SHA:-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa}" > "$out_file"
    : > "$header_file"
    [ "$write_out" = '%{http_code}' ] && printf '200'
    exit 0
    ;;
esac
exit 0
EOF

cat > "$BIN/logger" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$TEST_LOGGER_LOG"
EOF

cat > "$BIN/df" <<'EOF'
#!/usr/bin/env bash
printf 'Use%%\n 10%%\n'
EOF

chmod +x "$BIN/docker" "$BIN/curl" "$BIN/logger" "$BIN/df"

falhas=0
assert_eq() {
  local nome=$1 esperado=$2 obtido=$3
  if [ "$esperado" != "$obtido" ]; then
    echo "FALHA [$nome]: esperado [$esperado], obtido [$obtido]" >&2
    falhas=$((falhas + 1))
  fi
}

assert_contains() {
  local nome=$1 trecho=$2 texto=$3
  if ! grep -Fq -- "$trecho" <<< "$texto"; then
    echo "FALHA [$nome]: texto nao contem [$trecho]" >&2
    echo "  texto: $texto" >&2
    falhas=$((falhas + 1))
  fi
}

assert_not_contains() {
  local nome=$1 trecho=$2 texto=$3
  if grep -Fq -- "$trecho" <<< "$texto"; then
    echo "FALHA [$nome]: texto nao deveria conter [$trecho]" >&2
    echo "  texto: $texto" >&2
    falhas=$((falhas + 1))
  fi
}

rodar_cenario() {
  local dir=$1 stacks_json=$2
  mkdir -p "$dir/estado" "$dir/compose/10"
  printf 'topico-teste\n' > "$dir/.ntfy-topic"
  printf 'token-portainer\n' > "$dir/.portainer-token"
  cat /proc/sys/kernel/random/boot_id > "$dir/estado/boot"
  printf 'services:\n  web:\n    image: ghcr.io/pet/app-ativo:v1\n' > "$dir/compose/10/docker-compose.yml"
  : > "$dir/ntfy.log"
  : > "$dir/logger.log"

  PATH="$BIN:$PATH" \
  DIR="$dir" \
  COMPOSE="$dir/compose" \
  PORTAINER_TOKEN="$dir/.portainer-token" \
  GHCR_TOKEN="$dir/.sem-ghcr" \
  TEST_STACKS_JSON="$stacks_json" \
  TEST_RUNNING_IMAGES="ghcr.io/pet/app-ativo:v1" \
  TEST_NTFY_LOG="$dir/ntfy.log" \
  TEST_LOGGER_LOG="$dir/logger.log" \
    bash "$SCRIPT"
}

# --- Cenario 1: stacks em erro (Status == 4) e stacks que devem ser ignoradas ---
C1="$TMP/c1"
mkdir -p "$C1"
ERRO_LONGO=$(printf 'falha-%03d ' $(seq 1 40))

cat > "$C1/stacks.json" <<EOF
[
  {
    "Id": 10,
    "Name": "app-ativo",
    "Status": 1,
    "EntryPoint": "docker-compose.yml",
    "GitConfig": {
      "URL": "https://github.com/pet-eng-comp-org/app-ativo",
      "ReferenceName": "refs/heads/main",
      "ConfigHash": "1111111111111111111111111111111111111111"
    },
    "AutoUpdate": { "Interval": "5m" }
  },
  {
    "Id": 11,
    "Name": "app-parado",
    "Status": 2,
    "EntryPoint": "docker-compose.yml",
    "GitConfig": {
      "URL": "https://github.com/pet-eng-comp-org/app-parado",
      "ReferenceName": "refs/heads/main",
      "ConfigHash": "2222222222222222222222222222222222222222"
    },
    "DeploymentStatus": [
      { "Status": 4, "Time": 100, "Message": "erro antigo nao deve disparar" }
    ]
  },
  {
    "Id": 12,
    "Name": "app-subindo",
    "Status": 3,
    "EntryPoint": "docker-compose.yml",
    "GitConfig": {
      "URL": "https://github.com/pet-eng-comp-org/app-subindo",
      "ReferenceName": "refs/heads/main",
      "ConfigHash": "3333333333333333333333333333333333333333"
    },
    "DeploymentStatus": [
      { "Status": 3, "Time": 100 }
    ]
  },
  {
    "Id": 13,
    "Name": "stack-sem-git",
    "Status": 4,
    "EntryPoint": "docker-compose.yml",
    "GitConfig": null,
    "DeploymentStatus": [
      { "Status": 4, "Time": 100, "Message": "nao e git-ops" }
    ]
  },
  {
    "Id": 14,
    "Name": "app-auto-erro",
    "Status": 4,
    "EntryPoint": "docker-compose.yml",
    "GitConfig": {
      "URL": "https://github.com/pet-eng-comp-org/app-auto-erro",
      "ReferenceName": "refs/heads/main",
      "ConfigHash": "4444444444444444444444444444444444444444"
    },
    "AutoUpdate": { "Interval": "5m" },
    "DeploymentStatus": [
      { "Status": 3, "Time": 100 },
      { "Status": 4, "Time": 110, "Message": "erro anterior" },
      { "Status": 4, "Time": 120, "Message": "Cannot connect to the Docker daemon at unix:///var/run/docker.sock" }
    ]
  },
  {
    "Id": 15,
    "Name": "app-manual-erro",
    "Status": 4,
    "EntryPoint": "docker-compose.yml",
    "GitConfig": {
      "URL": "https://github.com/pet-eng-comp-org/app-manual-erro",
      "ReferenceName": "refs/heads/main",
      "ConfigHash": "5555555555555555555555555555555555555555"
    },
    "AutoUpdate": null,
    "DeploymentStatus": [
      { "Status": 4, "Time": 130, "Message": "manifest unknown" }
    ]
  },
  {
    "Id": 16,
    "Name": "app-multilinha",
    "Status": 4,
    "EntryPoint": "docker-compose.yml",
    "GitConfig": {
      "URL": "https://github.com/pet-eng-comp-org/app-multilinha",
      "ReferenceName": "refs/heads/main",
      "ConfigHash": "6666666666666666666666666666666666666666"
    },
    "DeploymentStatus": [
      { "Status": 4, "Time": 140, "Message": "failed to deploy:\n\tservice web: pull access denied\r\nexit status 1" }
    ]
  },
  {
    "Id": 17,
    "Name": "app-sem-msg",
    "Status": 4,
    "EntryPoint": "docker-compose.yml",
    "GitConfig": {
      "URL": "https://github.com/pet-eng-comp-org/app-sem-msg",
      "ReferenceName": "refs/heads/main",
      "ConfigHash": "7777777777777777777777777777777777777777"
    }
  },
  {
    "Id": 18,
    "Name": "app-erro-longo",
    "Status": 4,
    "EntryPoint": "docker-compose.yml",
    "GitConfig": {
      "URL": "https://github.com/pet-eng-comp-org/app-erro-longo",
      "ReferenceName": "refs/heads/main",
      "ConfigHash": "8888888888888888888888888888888888888888"
    },
    "DeploymentStatus": [
      { "Status": 4, "Time": 150, "Message": "$ERRO_LONGO" }
    ]
  }
]
EOF

# Token do GitHub presente para validar que app-ativo (Status == 1) continua passando pelo fluxo normal.
printf 'token-gh\n' > "$C1/.gh-token-pet-eng-comp-org"
rodar_cenario "$C1" "$C1/stacks.json"

falhando=$(cat "$C1/estado/falhando.txt")
ntfy=$(cat "$C1/ntfy.log")
log=$(cat "$C1/logger.log")

esperado_falhando=$(printf '%s\n' \
  "deploy-erro:app-auto-erro" \
  "deploy-erro:app-erro-longo" \
  "deploy-erro:app-manual-erro" \
  "deploy-erro:app-multilinha" \
  "deploy-erro:app-sem-msg")

assert_eq "chaves em falhando.txt" "$esperado_falhando" "$falhando"
assert_contains "titulo ntfy" "TITLE=VM: problema novo" "$ntfy"
assert_contains "ultima mensagem da stack auto" \
  "app-auto-erro: stack em erro no Portainer: Cannot connect to the Docker daemon at unix:///var/run/docker.sock" "$ntfy"
assert_not_contains "nao usa erro anterior" "erro anterior" "$ntfy"
assert_contains "stack manual tambem alerta" \
  "app-manual-erro: stack em erro no Portainer: manifest unknown" "$ntfy"
assert_contains "mensagem multilinha achatada" \
  "app-multilinha: stack em erro no Portainer: failed to deploy: service web: pull access denied exit status 1" "$ntfy"
assert_contains "stack sem mensagem tem fallback" \
  "app-sem-msg: stack em erro no Portainer: sem mensagem" "$ntfy"
assert_contains "mensagem longa truncada indica journalctl" \
  "journalctl -t monitor-vm" "$ntfy"
assert_contains "mensagem longa completa vai para o logger" \
  "falha-040" "$log"
assert_not_contains "ignora stack ativa" "app-ativo" "$ntfy"
assert_not_contains "ignora stack parada" "app-parado" "$ntfy"
assert_not_contains "ignora stack subindo" "app-subindo" "$ntfy"
assert_not_contains "ignora stack nao git-ops" "stack-sem-git" "$ntfy"

# Regressao: Status == 1 continua checando busca (registra deploy-desde.txt quando SHA diverge).
desde=$(cat "$C1/estado/deploy-desde.txt")
assert_contains "Status 1 segue checando busca" "busca:app-ativo aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa " "$desde"

# --- Cenario 2: recuperacao de Status == 4 para Status == 1 avisa resolvido ---
cat > "$C1/stacks-ok.json" <<'EOF'
[
  {
    "Id": 10,
    "Name": "app-ativo",
    "Status": 1,
    "EntryPoint": "docker-compose.yml",
    "GitConfig": {
      "URL": "https://github.com/pet-eng-comp-org/app-ativo",
      "ReferenceName": "refs/heads/main",
      "ConfigHash": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    },
    "AutoUpdate": { "Interval": "5m" }
  }
]
EOF

rodar_cenario "$C1" "$C1/stacks-ok.json"
falhando_pos=$(cat "$C1/estado/falhando.txt")
ntfy_pos=$(cat "$C1/ntfy.log")

assert_eq "falhando.txt esvazia apos recuperacao" "" "$falhando_pos"
assert_contains "avisa resolvido no ntfy" "TITLE=VM: resolvido" "$ntfy_pos"
assert_contains "lista stack recuperada" "deploy-erro:app-auto-erro" "$ntfy_pos"

if [ "$falhas" -gt 0 ]; then
  echo "$falhas assercao(oes) falharam." >&2
  exit 1
fi
echo "OK: todos os cenarios passaram."
