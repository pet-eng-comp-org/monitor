#!/usr/bin/env bash
# Checagens de dentro da VM, a cada 5 min pelo cron do root. Avisa no ntfy (topico
# em /opt/monitor/.ntfy-topic) so quando o estado muda, com lembrete a cada 6 h.
# A VM inteira fora do ar e coberta de fora: pelo workflow do repositorio (que o
# GitHub roda de horas em horas) e pelo healthchecks.io, que avisa se o sinal de
# vida mandado no fim de cada rodada para de chegar (endereco em $DIR/.hc-url).
set -uo pipefail

DIR=${DIR:-/opt/monitor}
ESTADO=$DIR/estado; mkdir -p "$ESTADO"; touch "$ESTADO/falhando.txt" "$ESTADO/aviso" "$ESTADO/restarts.txt"
TOPICO=$(cat "$DIR/.ntfy-topic" 2>/dev/null)
DISCO_LIMITE=${DISCO_LIMITE:-85}
LOOP_LIMITE=3          # reinicios de um mesmo container entre duas rodadas
LEMBRETE_S=$((6 * 3600))
GRACA_S=$((15 * 60))   # logo depois do boot, containers em loop sao a VM subindo

problemas=()   # "chave<TAB>descricao"; a chave identifica o problema entre rodadas
uptime_s=$(cut -d. -f1 /proc/uptime)

# Portainer: a VM nao alcanca o 9443 pelo host (DOCKER-USER so aceita a VPN), entao
# a chamada sai de um container na rede do proprio Portainer, como no backup.
if ! docker run --rm --network container:portainer curlimages/curl:8.23.0@sha256:3fb7e13e5d179a845c97d78204f3f1064d1907037f26a3ebf91710571151fd93 \
     -skf -m 15 -o /dev/null https://localhost:9443/api/status 2>/dev/null; then
  problemas+=("portainer"$'\t'"Portainer nao responde em /api/status")
  portainer_fora=1
fi

# Portainer pelo endereco de uso (https://docker.pet.inf.ufes.br:9443, Traefik com
# Let's Encrypt). Com certificado invalido o Chrome nem deixa prosseguir (HSTS do
# ufes.br). A VM nao esta na lista da VPN, entao o certo daqui e 403; 000 e TLS
# invalido ou rota sumida. Avisa 14 dias antes de vencer (o Traefik renova com 30).
tf=$(docker inspect traefik --format '{{(index .NetworkSettings.Networks "traefik").IPAddress}}' 2>/dev/null)
saida=$(docker run --rm --network traefik curlimages/curl:8.23.0@sha256:3fb7e13e5d179a845c97d78204f3f1064d1907037f26a3ebf91710571151fd93 -s -m 15 -o /dev/null \
  -w '%{http_code}\n%{certs}' --resolve "docker.pet.inf.ufes.br:9443:$tf" \
  https://docker.pet.inf.ufes.br:9443/ 2>/dev/null)
code=$(head -1 <<<"$saida")
if [ "$code" != 403 ]; then
  problemas+=("portainer-tls"$'\t'"Portainer em docker.pet.inf.ufes.br:9443 respondeu '$code' (esperado 403 daqui): certificado invalido ou rota do Traefik sumiu")
else
  vence=$(sed -n 's/^Expire date: *//p' <<<"$saida" | head -1)
  vence_s=$(date -d "$vence" +%s 2>/dev/null || echo 0)
  [ $(( vence_s - $(date +%s) )) -lt $((14 * 86400)) ] && \
    problemas+=("portainer-cert"$'\t'"Certificado de docker.pet.inf.ufes.br vence em $(date -d "$vence" +%d/%m/%Y): Traefik nao renovou (docker logs traefik | grep -i acme)")
fi

for mp in / /var/lib/docker; do
  uso=$(df --output=pcent "$mp" | tail -1 | tr -dc 0-9)
  [ "$uso" -ge "$DISCO_LIMITE" ] && problemas+=("disco:$mp"$'\t'"Disco $mp em ${uso}%")
done

# Containers parados, reiniciando ou unhealthy. Stack parada de proposito no
# Portainer remove os containers, entao nao aparece aqui. Container de uma vez
# so (restart "no", como o init do boca-game-jam) que terminou com codigo 0 fez
# o trabalho dele: nao e queda.
# A saude vai por ultimo: vazia no meio, o read juntaria as tabulacoes e
# deslocaria os campos.
while IFS=$'\t' read -r nome estado codigo politica saude; do
  [ "$uptime_s" -lt "$GRACA_S" ] && continue
  [ "$estado" = exited ] && [ "$codigo" = 0 ] && [ "$politica" = no ] && continue
  case "$estado" in
    running) [ "$saude" = unhealthy ] && problemas+=("unhealthy:$nome"$'\t'"$nome unhealthy") ;;
    *)       problemas+=("parado:$nome"$'\t'"$nome em estado $estado") ;;
  esac
done < <(docker ps -a --format '{{.Names}}' | xargs -r docker inspect \
          --format '{{.Name}}{{"\t"}}{{.State.Status}}{{"\t"}}{{.State.ExitCode}}{{"\t"}}{{.HostConfig.RestartPolicy.Name}}{{"\t"}}{{if .State.Health}}{{.State.Health.Status}}{{end}}' \
          | sed 's#^/##')

# Loop de reinicio: o RestartCount cresce mesmo quando o container aparece "running".
atuais=$(docker ps -a --format '{{.Names}}' | xargs -r docker inspect --format '{{.Name}} {{.RestartCount}}' | sed 's#^/##')
while read -r nome n; do
  antes=$(awk -v c="$nome" '$1==c{print $2}' "$ESTADO/restarts.txt")
  [ "$uptime_s" -ge "$GRACA_S" ] && [ -n "$antes" ] && [ $((n - antes)) -ge "$LOOP_LIMITE" ] && \
    problemas+=("loop:$nome"$'\t'"$nome reiniciou $((n - antes))x em 5 min")
done <<< "$atuais"
echo "$atuais" > "$ESTADO/restarts.txt"

# Deploy git-ops: o que roda tem que ser o que esta no ramo do repositorio.
#   erro   - stack em Status 4 no Portainer (deploy falhou): avisa na hora com a
#            ultima mensagem de DeploymentStatus, inclusive em stack manual.
#   busca  - o Portainer trouxe o ultimo commit? ConfigHash da stack == HEAD do
#            ramo no GitHub. Para de bater se o token do Portainer vence ou o
#            repositorio muda de nome ou de dono. So em stack com polling ou
#            webhook: a de atualizacao manual fica para tras de proposito.
#   aplica - os containers rodam o compose que ele trouxe? Toda linha image:
#            literal do compose tem container, e nenhum container roda outra
#            versao de um repositorio que o compose cita. Linha com ${VAR} e
#            servico so com build: ficam de fora (nome resolvido nao esta no
#            arquivo); compose com profiles: nao cobra container faltando.
# O Portainer consulta o repo a cada 5 min, entao diferenca logo depois de um push
# e normal: so vira problema quando a MESMA diferenca dura ATRASO_S.
# Token do GitHub em $DIR/.gh-token-<dono> (600): o mesmo que o Portainer usa para
# aquele dono, entao vencer o dele aparece aqui. Sem o arquivo, a busca das stacks
# daquele dono nao e checada. Aviso TOKEN_AVISO_S antes do vencimento.
COMPOSE=${COMPOSE:-/var/lib/docker/volumes/portainer_data/_data/compose}
PORTAINER_TOKEN=${PORTAINER_TOKEN:-/opt/backups/.portainer-token}
ATRASO_S=$((15 * 60))
TOKEN_AVISO_S=$((30 * 86400))
touch "$ESTADO/deploy-desde.txt"
SEG=$(mktemp -d); trap 'rm -rf "$SEG"' EXIT

# atrasado <chave> <marca>: verdadeiro se <chave> esta com a mesma <marca> (commit
# esperado) ha ATRASO_S ou mais. Commit novo zera o relogio.
atrasado() {
  local t
  t=$(awk -v c="$1" -v m="$2" '$1==c && $2==m {print $3}' "$ESTADO/deploy-desde.txt")
  t=${t:-$(date +%s)}
  echo "$1 $2 $t" >> "$SEG/desde"
  [ $(( $(date +%s) - t )) -ge "$ATRASO_S" ]
}

# Tokens vao ao curl por arquivo (-H @), nao pela linha de comando, que aparece no ps.
# A resposta de /api/stacks traz o Env das stacks em claro: nao sai do jq.
printf 'X-API-Key: %s\n' "$(cat "$PORTAINER_TOKEN" 2>/dev/null)" > "$SEG/portainer"
if [ -n "${portainer_fora:-}" ]; then
  :  # ja avisado acima; sem a API nao ha o que comparar
elif docker run --rm --user root --network container:portainer -v "$SEG:/seg" curlimages/curl:8.23.0@sha256:3fb7e13e5d179a845c97d78204f3f1064d1907037f26a3ebf91710571151fd93 \
     -skf -m 30 -H @/seg/portainer -o /seg/stacks.json https://localhost:9443/api/stacks 2>/dev/null; then
  declare -A token_visto=()
  # Separador \x1f, nao tab: tab e espaco em branco para o read, e ReferenceName
  # vazio (ramo padrao) juntaria os campos.
  while IFS=$'\x1f' read -r id nome status url ref hash arquivo auto erro; do
    if [ "$status" = 4 ]; then
      if [ "${#erro}" -gt 300 ]; then
        logger -t monitor-vm "$nome: stack em erro no Portainer: $erro"
        erro="${erro:0:300}... (detalhe: journalctl -t monitor-vm)"
      fi
      problemas+=("deploy-erro:$nome"$'\t'"$nome: stack em erro no Portainer: ${erro:-sem mensagem}")
      continue
    fi

    repo=${url#https://github.com/}; repo=${repo%.git}; dono=${repo%%/*}
    tok="$DIR/.gh-token-$dono"
    if [ "$auto" = true ] && [ -r "$tok" ]; then
      printf 'Authorization: Bearer %s\n' "$(cat "$tok")" > "$SEG/gh"
      ramo=${ref#refs/heads/}; ramo=${ramo:-HEAD}
      rm -f "$SEG/cab" "$SEG/sha"
      code=$(curl -s -m 20 -o "$SEG/sha" -D "$SEG/cab" -w '%{http_code}' -H @"$SEG/gh" \
               -H 'Accept: application/vnd.github.sha' "https://api.github.com/repos/$repo/commits/$ramo")
      if [ "$code" = 200 ]; then
        remoto=$(cat "$SEG/sha")
        [ "$remoto" != "$hash" ] && atrasado "busca:$nome" "$remoto" && \
          problemas+=("deploy-busca:$nome"$'\t'"$nome: Portainer parado em ${hash:0:7}, $ramo ja esta em ${remoto:0:7}")
      elif atrasado "github:$nome" "$code"; then
        problemas+=("deploy-github:$nome"$'\t'"$nome: GitHub respondeu HTTP $code para $repo (token vencido ou sem acesso?)")
      fi
      vence=$(tr -d '\r' < "$SEG/cab" | sed -n 's/^github-authentication-token-expiration: //Ip')
      vence_s=; [ -n "$vence" ] && vence_s=$(date -d "$vence" +%s 2>/dev/null)  # date -d "" = hoje
      if [ -n "$vence_s" ] && [ -z "${token_visto[$dono]:-}" ]; then
        token_visto[$dono]=1
        [ $(( vence_s - $(date +%s) )) -lt "$TOKEN_AVISO_S" ] && \
          problemas+=("token-vence:$dono"$'\t'"Token do GitHub de $dono vence em $(date -d "$vence" +%d/%m/%Y): trocar no Portainer e em $tok")
      fi
    fi

    compose="$COMPOSE/$id/$arquivo"
    esperadas=$(sed -nE "s/^[[:space:]]*image:[[:space:]]*['\"]?([^'\" #]+).*/\1/p" "$compose" 2>/dev/null \
                  | grep -v '\$' | sort -u)
    rodando=$(docker ps -aq --filter "label=com.docker.compose.project=$nome" \
                | xargs -r docker inspect --format '{{.Config.Image}}' | sort -u)
    faltando=$(comm -23 <(echo "$esperadas") <(echo "$rodando") | sed '/^$/d')
    grep -qE '^[[:space:]]*profiles:' "$compose" 2>/dev/null && faltando=
    # repositorio = imagem sem @digest e sem :tag (o : depois da ultima /)
    repos=$(echo "$esperadas" | sed -E 's/@.*//; s#:[^/:]*$##' | sort -u)
    velhas=$(comm -13 <(echo "$esperadas") <(echo "$rodando") | sed '/^$/d' \
               | while read -r img; do
                   r=$(echo "$img" | sed -E 's/@.*//; s#:[^/:]*$##')
                   grep -qxF "$r" <<< "$repos" && echo "$img"
                 done)
    if [ -n "$faltando$velhas" ] && atrasado "aplica:$nome" "$hash"; then
      logger -t monitor-vm "$nome: sem container [$(echo $faltando)], versao antiga rodando [$(echo $velhas)]"
      problemas+=("deploy-aplica:$nome"$'\t'"$nome: containers nao rodam o compose de ${hash:0:7} (detalhe: journalctl -t monitor-vm)")
    fi
  done < <(jq -r '.[] | select(.GitConfig != null and (.Status == 1 or .Status == 4))
                  | [.Id, .Name, .Status, (.GitConfig.URL // ""), (.GitConfig.ReferenceName // ""), (.GitConfig.ConfigHash // ""), (.EntryPoint // ""),
                     ((.AutoUpdate.Interval // "") != "" or (.AutoUpdate.Webhook // "") != ""),
                     (([(.DeploymentStatus // [])[] | select(.Status == 4 and (.Message // "") != "") | .Message] | last // "")
                       | gsub("[\r\n\t\u001f ]+"; " ") | sub("^ "; "") | sub(" $"; ""))]
                  | map(tostring) | join("\u001f")' "$SEG/stacks.json")
  sort -o "$ESTADO/deploy-desde.txt" "$SEG/desde" 2>/dev/null || : > "$ESTADO/deploy-desde.txt"
else
  problemas+=("deploy-api"$'\t'"API do Portainer recusou /api/stacks: checagem de deploy parada (token em $PORTAINER_TOKEN?)")
fi

# Token que baixa as imagens do GHCR (vm-pet-ghcr, conta pet-eng-comp-ufes,
# so read:packages). Usado no docker login do root e no registro "GHCR" do
# Portainer; se vencer, nenhuma stack consegue baixar imagem nova.
GHCR_TOKEN=${GHCR_TOKEN:-/root/.gh-vm-pet-ghcr}
if [ -r "$GHCR_TOKEN" ]; then
  printf 'Authorization: Bearer %s\n' "$(cat "$GHCR_TOKEN")" > "$SEG/ghcr"
  rm -f "$SEG/cab-ghcr"
  code=$(curl -s -m 20 -o /dev/null -D "$SEG/cab-ghcr" -w '%{http_code}' -H @"$SEG/ghcr" https://api.github.com/user)
  if [ "$code" != 200 ]; then
    problemas+=("token-ghcr"$'\t'"Token vm-pet-ghcr (imagens do GHCR) recusado pelo GitHub (HTTP $code): stacks nao baixam imagem nova")
  else
    vence=$(tr -d '\r' < "$SEG/cab-ghcr" | sed -n 's/^github-authentication-token-expiration: //Ip')
    vence_s=; [ -n "$vence" ] && vence_s=$(date -d "$vence" +%s 2>/dev/null)
    [ -n "$vence_s" ] && [ $(( vence_s - $(date +%s) )) -lt "$TOKEN_AVISO_S" ] && \
      problemas+=("token-vence:ghcr"$'\t'"Token vm-pet-ghcr vence em $(date -d "$vence" +%d/%m/%Y): criar outro na conta pet-eng-comp-ufes e trocar em $GHCR_TOKEN, no docker login do root e no registro GHCR do Portainer")
  fi
fi

agora=$(printf '%s\n' "${problemas[@]}" | cut -f1 | sed '/^$/d' | sort)
antes=$(sort "$ESTADO/falhando.txt")
novas=$(comm -13 <(echo "$antes") <(echo "$agora") | sed '/^$/d')
resolvidas=$(comm -23 <(echo "$antes") <(echo "$agora") | sed '/^$/d')
detalhes=$(printf '%s\n' "${problemas[@]}" | cut -f2 | sed '/^$/d')
ultimo=$(cat "$ESTADO/aviso"); ultimo=${ultimo:-0}; agora_s=$(date +%s)

avisar() { # titulo prioridade tags texto
  logger -t monitor-vm "$1 | $4"
  [ -z "$TOPICO" ] && return
  curl -s -m 20 -o /dev/null -H "Title: $1" -H "Priority: $2" -H "Tags: $3" -d "$4" "https://ntfy.sh/$TOPICO"
  echo "$agora_s" > "$ESTADO/aviso"
}

# Boot novo: um aviso so, com quanto tempo a VM ficou fora e se desligou direito.
boot=$(cat /proc/sys/kernel/random/boot_id)
if [ "$(cat "$ESTADO/boot" 2>/dev/null)" != "$boot" ]; then
  if [ -s "$ESTADO/boot" ]; then
    ligou=$(uptime -s)
    fim=$(journalctl -b -1 -n 1 -o short-iso --no-pager 2>/dev/null | awk 'NR==1{print $1}')
    if journalctl -b -1 -n 300 --no-pager 2>/dev/null | grep -qE 'Reached target .*(Power-Off|Reboot|System Reboot)|systemd-shutdown|Journal stopped'; then
      como="desligamento normal"
    else
      como="desligou de repente (queda de energia ou do host do LAR?)"
    fi
    if [ -n "$fim" ]; then
      fora="fora desde $(date -d "$fim" '+%d/%m %H:%M'), $(( ($(date -d "$ligou" +%s) - $(date -d "$fim" +%s)) / 60 )) min"
    else
      fora="sem registro do boot anterior"
    fi
    avisar "VM: reiniciou" high arrows_counterclockwise "Ligou $(date -d "$ligou" '+%d/%m %H:%M'); $fora; $como. Reinicios de container nos primeiros $((GRACA_S / 60)) min nao viram alerta."
  fi
  echo "$boot" > "$ESTADO/boot"
fi

[ -n "$resolvidas" ] && avisar "VM: resolvido" default white_check_mark "$(echo $resolvidas)"
if [ -n "$novas" ]; then avisar "VM: problema novo" high rotating_light "$detalhes"
elif [ -n "$agora" ] && [ $((agora_s - ultimo)) -ge $LEMBRETE_S ]; then avisar "VM: ainda com problema" high warning "$detalhes"; fi

echo "$agora" > "$ESTADO/falhando.txt"

# Versao nova do Portainer: um aviso por versao, prioridade normal. Nao e
# problema, entao nao entra em falhando.txt nem no lembrete de 6 h (e devolve o
# relogio do lembrete como estava). Atualizar continua a pedido, com o
# portainer-atualiza: copia o banco (que migra na primeira subida) e volta sozinho.
if [ -z "${portainer_fora:-}" ] && docker run --rm --user root --network container:portainer -v "$SEG:/seg" curlimages/curl:8.23.0@sha256:3fb7e13e5d179a845c97d78204f3f1064d1907037f26a3ebf91710571151fd93 \
     -skf -m 30 -H @/seg/portainer -o /seg/versao.json https://localhost:9443/api/system/version 2>/dev/null; then
  nova=$(jq -r 'select(.UpdateAvailable == true) | .LatestVersion // empty' "$SEG/versao.json")
  if [ -n "$nova" ] && [ "$nova" != "$(cat "$ESTADO/portainer-avisado" 2>/dev/null)" ]; then
    relogio=$(cat "$ESTADO/aviso")
    avisar "VM: Portainer $nova disponivel" default package \
      "Rodando $(jq -r '.ServerVersion' "$SEG/versao.json"). Atualizar na VM: sudo portainer-atualiza 'portainer/portainer-ce:$nova@sha256:<digest>'"
    echo "$relogio" > "$ESTADO/aviso"
    echo "$nova" > "$ESTADO/portainer-avisado"
  fi
fi

# Sinal de vida para o healthchecks.io: se parar de chegar, ele avisa no ntfy.
if [ -r "$DIR/.hc-url" ]; then curl -fsS -m 10 --retry 3 -o /dev/null "$(cat "$DIR/.hc-url")"; fi
