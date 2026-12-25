#!/usr/bin/env bash
set -euo pipefail

readonly SPEC_URL='https://docs.veriko.mx/openapi.yaml'
readonly BASE_BRANCH
readonly KEEPALIVE_BRANCH='automation/keep-schedules-active'
readonly KEEPALIVE_DAYS=45
readonly PR_TITLE='Sincronizar el spec público'
readonly COMMIT_MESSAGE='Sincronizar el spec público'
readonly CI_WORKFLOW="${CI_WORKFLOW:-CI}"
readonly DRAFT="${DRAFT:-false}"
readonly SUMMARY_FILE="${SUMMARY_FILE:-}"

if [[ "$AUTO_MERGE" == 'true' && "$DRAFT" == 'true' ]]; then
  echo '::error::auto_merge y draft no pueden ser true a la vez: un borrador no se fusiona.' >&2
  exit 1
fi

temporary_directory="$(mktemp -d)"
trap 'rm -rf "$temporary_directory"' EXIT
downloaded_spec="$temporary_directory/openapi.yaml"
body_file="$temporary_directory/pr-body.md"
checks_file="$temporary_directory/checks.json"
failure_file="$temporary_directory/failures.log"
summary_content=''

git config user.name 'veriko-labs[bot]'
git config user.email '330955500+veriko-labs[bot]@users.noreply.github.com'

curl --fail --location --silent --show-error \
  --retry 3 --retry-all-errors \
  --output "$downloaded_spec" \
  "$SPEC_URL"

python "$VALIDATOR" "$downloaded_spec"

maintain_schedule() {
  local now last_commit age_days
  now="$(date +%s)"

  if git fetch --quiet origin "$KEEPALIVE_BRANCH"; then
    last_commit="$(git show -s --format=%ct FETCH_HEAD)"
    age_days="$(( (now - last_commit) / 86400 ))"
    if (( age_days < KEEPALIVE_DAYS )); then
      echo "La actividad preventiva tiene ${age_days} día(s); no hace falta renovarla."
      return
    fi
  fi

  git switch --force-create "$KEEPALIVE_BRANCH" "origin/$BASE_BRANCH"
  git commit --allow-empty --message 'Mantener activa la sincronización programada'
  git push --force origin "HEAD:$KEEPALIVE_BRANCH"
  echo "Actividad preventiva renovada en $KEEPALIVE_BRANCH."
}

append_summary() {
  local target="$1"
  if [[ -n "$summary_content" ]]; then
    {
      echo
      echo '## Resumen'
      echo
      echo "$summary_content"
    } >> "$target"
  fi
}

if cmp --silent "$downloaded_spec" "$SPEC_PATH"; then
  echo "$SPEC_PATH ya coincide con $SPEC_URL."
  maintain_schedule
  exit 0
fi

pr_number="$(gh pr list \
  --repo "$GITHUB_REPOSITORY" \
  --head "$SYNC_BRANCH" \
  --base "$BASE_BRANCH" \
  --state open \
  --json number \
  --jq '.[0].number // empty')"

# La rama se arma siempre sobre la base actual: la fusión es por avance rápido
# y GitHub no corre el CI de un PR con conflictos. Los commits del bot se
# descartan porque se regeneran; los que alguien agregó se conservan.
git fetch --quiet origin "$BASE_BRANCH"
remote_tip=''
if git fetch --quiet origin "+$SYNC_BRANCH:refs/remotes/origin/$SYNC_BRANCH"; then
  remote_tip="$(git rev-parse "refs/remotes/origin/$SYNC_BRANCH")"
fi

git switch --force-create "$SYNC_BRANCH" "origin/$BASE_BRANCH"

if [[ -n "$pr_number" && -n "$remote_tip" ]]; then
  while read -r commit; do
    if [[ "$(git show -s --format=%s "$commit")" == "$COMMIT_MESSAGE" ]]; then
      continue
    fi
    if ! git cherry-pick --allow-empty "$commit" </dev/null; then
      git cherry-pick --abort || true
      echo "::error::El commit ${commit:0:7} de $SYNC_BRANCH no aplica sobre $BASE_BRANCH. Resuelve el conflicto en la rama; la sincronización no la modificó." >&2
      exit 1
    fi
  done < <(git rev-list --reverse --no-merges "origin/$BASE_BRANCH..$remote_tip")
fi

mkdir -p "$(dirname "$SPEC_PATH")"
cp "$downloaded_spec" "$SPEC_PATH"

export VERIKO_SYNC_SUMMARY_FILE="$SUMMARY_FILE"
if [[ -n "$SUMMARY_FILE" ]]; then
  mkdir -p "$(dirname "$SUMMARY_FILE")"
  rm -f "$SUMMARY_FILE"
fi
bash -euo pipefail -c "$REGENERATE_COMMAND"
if [[ -n "$SUMMARY_FILE" && -s "$SUMMARY_FILE" ]]; then
  summary_content="$(cat "$SUMMARY_FILE")"
fi

git add --all

if ! git diff --cached --quiet; then
  git commit --message "$COMMIT_MESSAGE"
fi

if [[ -n "$pr_number" && -n "$remote_tip" ]] \
  && git merge-base --is-ancestor "origin/$BASE_BRANCH" "$remote_tip" \
  && git diff --quiet "$remote_tip" HEAD; then
  echo "$SYNC_BRANCH ya lleva este contenido sobre $BASE_BRANCH; no hace falta empujarla."
else
  git push --force-with-lease="$SYNC_BRANCH:$remote_tip" \
    origin "$SYNC_BRANCH"
fi

cat > "$body_file" <<EOF
## Resultado

**Pendiente:** el CI está comprobando el cambio publicado.

- Fuente: [$SPEC_URL]($SPEC_URL)
- Copia: \`$SPEC_PATH\`
- Rama del bot: \`$SYNC_BRANCH\`

El cuerpo se actualizará con el resultado.
EOF
append_summary "$body_file"

if [[ -z "$pr_number" ]]; then
  create_args=(
    --repo "$GITHUB_REPOSITORY"
    --base "$BASE_BRANCH"
    --head "$SYNC_BRANCH"
    --title "$PR_TITLE"
    --body-file "$body_file"
  )
  if [[ "$DRAFT" == 'true' ]]; then
    create_args+=(--draft)
  fi
  pr_url="$(gh pr create "${create_args[@]}")"
  pr_number="${pr_url##*/}"
else
  gh pr edit "$pr_number" --repo "$GITHUB_REPOSITORY" --body-file "$body_file"
fi

wait_for_checks() {
  local pending ci_total
  for _ in $(seq 1 "${CHECK_ATTEMPTS:-120}"); do
    if ! gh pr checks "$pr_number" \
      --repo "$GITHUB_REPOSITORY" \
      --json name,bucket,link,workflow > "$checks_file"; then
      if [[ ! -s "$checks_file" ]]; then
        echo '[]' > "$checks_file"
      fi
    fi

    # Sólo cuenta como terminado si corrió el CI del repositorio: otros checks,
    # como CodeQL, aparecen aunque ese workflow no haya arrancado.
    ci_total="$(jq --arg ci "$CI_WORKFLOW" '[.[] | select(.workflow == $ci)] | length' "$checks_file")"
    pending="$(jq '[.[] | select(.bucket == "pending")] | length' "$checks_file")"
    if (( ci_total > 0 && pending == 0 )); then
      return 0
    fi
    sleep "${CHECK_INTERVAL:-10}"
  done
  return 1
}

if ! wait_for_checks; then
  cat > "$body_file" <<EOF
## Resultado

**Rojo — el CI no arrancó o no terminó dentro de 20 minutos.**

- Fuente: [$SPEC_URL]($SPEC_URL)
- Copia: \`$SPEC_PATH\`

El PR queda abierto. Revisa si algún job no arrancó o quedó pendiente.
EOF
  append_summary "$body_file"
  gh pr edit "$pr_number" --repo "$GITHUB_REPOSITORY" --body-file "$body_file"
  exit 1
fi

failed_count="$(jq '[.[] | select(.bucket == "fail" or .bucket == "cancel")] | length' "$checks_file")"

if (( failed_count == 0 )); then
  cat > "$body_file" <<EOF
## Resultado

**Verde — cambio editorial o fuera de lo cubierto por los clientes actuales.**

- Fuente: [$SPEC_URL]($SPEC_URL)
- Copia: \`$SPEC_PATH\`
- CI: todos los jobs terminaron correctamente.
EOF
  append_summary "$body_file"
  gh pr edit "$pr_number" --repo "$GITHUB_REPOSITORY" --body-file "$body_file"

  if [[ "$AUTO_MERGE" == 'true' ]]; then
    python "$FUSIONAR" --pr "$pr_number" --esperar 600
    git push origin --delete "$SYNC_BRANCH" || true
  fi
  exit 0
fi

: > "$failure_file"
{
  echo 'Resumen de checks:'
  jq -r '.[] | "- \(.workflow // "CI") / \(.name): \(.bucket)"' "$checks_file"
  echo
} >> "$failure_file"
while read -r run_id; do
  gh run view "$run_id" --repo "$GITHUB_REPOSITORY" --log-failed >> "$failure_file" 2>&1 || true
done < <(
  jq -r '.[] | select(.bucket == "fail" or .bucket == "cancel") | .link' "$checks_file" \
    | sed -nE 's#.*?/actions/runs/([0-9]+).*#\1#p' \
    | sort -u
)

if grep --quiet --extended-regexp \
  'familias del spec no traen operaciones|operaciones de máquina a máquina sin método' \
  "$failure_file"; then
  classification='Rojo — hay una operación de máquina a máquina nueva sin método.'
else
  classification='Rojo — cambió una operación que el cliente ya cubre.'
fi

python - "$failure_file" <<'PY'
from pathlib import Path
import re
import sys

path = Path(sys.argv[1])
text = re.sub(r"\x1b\[[0-9;]*m", "", path.read_text(encoding="utf-8", errors="replace"))
text = text.replace("```", "` ` `")
lines = text.splitlines()
pattern = re.compile(
    r"not ok|failureType|error:|Expected values|ERR_ASSERTION|"
    r"operaciones de máquina a máquina|familias del spec|# fail|##\[error\]",
    re.IGNORECASE,
)
ranges = [(0, min(12, len(lines)))]
for index, line in enumerate(lines):
    if pattern.search(line):
        ranges.append((max(0, index - 4), min(len(lines), index + 21)))

merged = []
for start, end in sorted(ranges):
    if merged and start <= merged[-1][1]:
        merged[-1] = (merged[-1][0], max(merged[-1][1], end))
    else:
        merged.append((start, end))

excerpt = "\n\n[…]\n\n".join("\n".join(lines[start:end]) for start, end in merged)
path.write_text(excerpt[-30000:], encoding="utf-8")
PY

cat > "$body_file" <<EOF
## Resultado

**$classification**

- Fuente: [$SPEC_URL]($SPEC_URL)
- Copia: \`$SPEC_PATH\`
- Acción: el PR queda abierto hasta que el cliente refleje el contrato publicado.

<details>
<summary>Fallo del CI</summary>

\`\`\`text
$(cat "$failure_file")
\`\`\`

</details>
EOF
append_summary "$body_file"

gh pr edit "$pr_number" --repo "$GITHUB_REPOSITORY" --body-file "$body_file"
exit 1
