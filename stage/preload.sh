#!/usr/bin/env bash
# The preloaded cluster for step 4: the real schema and a million rows, ready
# before the talk, because loading them live over a venue's Wi-Fi takes
# minutes. Step 4 switches psql A from the cluster made on stage to this one.
#
#   AWS_PROFILE=bowes stage/preload.sh
#
# dat401-start runs it in the background, the way it gets Claude Code ready.
# Safe to re-run, and quick once it's done:
#   - finds the cluster tagged Name=dat403-preloaded (makes it if there's none);
#   - applies sql/01-schema.sql if the tables aren't there;
#   - loads the sample data (sql/05-load-sample-data.sh) unless it's there;
#   - undoes what a rehearsal did to it (step 5 and 7's indexes, step 6's
#     foreign key, step 9's CDC stream), so the talk starts from the same place;
#   - writes its endpoint to stage/.preloaded-endpoint (the stage reads it).
#
# Environment: AWS_PROFILE, PRELOAD_REGION (us-west-2). Progress: stage/.preload.log.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
# One at a time (dat401-start runs it, and so might you): a second run waits,
# then finds the first one's cluster and data.
LOCK="stage/.preload.lock"
until mkdir "$LOCK" 2>/dev/null; do
  pid="$(cat "$LOCK/pid" 2>/dev/null || true)"
  if [[ -n "$pid" ]] && ! kill -0 "$pid" 2>/dev/null; then rm -rf "$LOCK"; continue; fi
  sleep 2
done
echo $$ > "$LOCK/pid"
trap 'rm -rf "$LOCK"' EXIT
# The talk's Region, whatever the shell has (a stray AWS_REGION once made it in us-east-1).
REGION="${PRELOAD_REGION:-us-west-2}"
NAME="dat403-preloaded"
OUT="stage/.preloaded-endpoint"
export AWS_REGION="$REGION" AWS_PAGER=""
rm -f "$OUT"

say() { printf '%s %s\n' "$(date +%H:%M:%S)" "$*"; }

# The newest live cluster with the tag.
cluster_id() {
  local arn id status
  for arn in $(aws resourcegroupstaggingapi get-resources --resource-type-filters dsql:cluster \
      --tag-filters "Key=Name,Values=$NAME" --query 'ResourceTagMappingList[].ResourceARN' --output text); do
    id="${arn##*/}"
    status="$(aws dsql get-cluster --identifier "$id" --query status --output text 2>/dev/null || true)"
    case "$status" in
      ACTIVE | CREATING | IDLE | INACTIVE) echo "$id"; return ;;
    esac
  done
}

ID="$(cluster_id)"
if [[ -z "$ID" ]]; then
  ID="$(aws dsql create-cluster --tags "Name=$NAME,project=dat401-reinvent-2026" --query identifier --output text)"
  say "made cluster $ID ($NAME)"
else
  say "found cluster $ID ($NAME)"
fi
aws dsql wait cluster-active --identifier "$ID"

export PGHOST="$ID.dsql.$REGION.on.aws" PGUSER=admin PGDATABASE=postgres PGSSLMODE=require
PGPASSWORD="$(aws dsql generate-db-connect-admin-auth-token --hostname "$PGHOST" --expires-in 3600)"
export PGPASSWORD
q() { psql -X -At -v ON_ERROR_STOP=1 -c "$1"; }

if [[ "$(q "select count(*) from information_schema.tables where table_name in ('users','posts','comments')")" != 3 ]]; then
  say "applying sql/01-schema.sql"
  psql -X -q -v ON_ERROR_STOP=1 -f sql/01-schema.sql
fi

if (( $(q "select count(*) from comments") < 1000000 )); then
  say "loading the sample data (a minute or two on slow Wi-Fi)"
  ./sql/05-load-sample-data.sh
else
  say "sample data already there"
fi

# Undo a rehearsal: the talk adds these itself, and step 6's second race
# deletes the hello-dsql post for good.
if [[ "$(q "select count(*) from posts where slug = 'hello-dsql'")" == 0 ]]; then
  say "putting back the hello-dsql post and its first comment"
  q "insert into posts (author_id, slug, title, body, metadata) select id, 'hello-dsql', 'Hello, DSQL', 'Serverless scale, relational model. Let''s build a blog.', '{\"category\": \"databases\", \"tags\": [\"dsql\", \"postgres\"], \"readingMinutes\": 3}' from users where username = 'marc'" >/dev/null
  q "insert into comments (post_id, user_id, body) select p.id, u.id, 'First!' from posts p, users u where p.slug = 'hello-dsql' and u.username = 'raluca'" >/dev/null
fi
q "drop index if exists posts_recent_idx" >/dev/null
q "drop index if exists posts_category_idx" >/dev/null
q "alter table comments drop constraint if exists comments_post_fk" >/dev/null
for s in $(aws dsql list-streams --cluster-identifier "$ID" --query 'streams[].streamIdentifier' --output text 2>/dev/null || true); do
  [[ "$s" == "None" ]] && continue
  say "deleting CDC stream $s (a rehearsal's)"
  aws dsql delete-stream --cluster-identifier "$ID" --stream-identifier "$s" >/dev/null || true
done

say "ready: $(q "select count(*) from posts") posts, $(q "select count(*) from comments") comments"
echo "$PGHOST" > "$OUT"
say "PRELOADED $PGHOST"
