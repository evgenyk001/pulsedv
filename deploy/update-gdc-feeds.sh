#!/usr/bin/env bash
set -euo pipefail
umask 077

release=${1:?Нужен коммит с поддержкой фидов GDC}
cd /opt/pulsedv
exec 9>/run/lock/pulsedv-domoplaner.lock
flock -n 9
python3 -c 'import yaml'

work=$(mktemp -d /root/pulsedv-gdc.XXXXXX)
override_temp=$(mktemp /opt/pulsedv/.compose.gdc.XXXXXX)
trap 'rm -rf -- "$work/stage"; rm -f -- "$override_temp"' EXIT
mkdir "$work/stage"
stage="$work/stage"
cat > "$stage/urls"
override=compose.override.yaml
base=(docker compose -f compose.yaml)
compose=("${base[@]}" -f "$override")
cp -p "$override" "$work/compose.override.before.yaml"
old_worker=$("${compose[@]}" ps -q worker)
test -n "$old_worker"
old_image=$(docker inspect --format '{{.Image}}' "$old_worker")
image="pulsedv-worker-gdc:${work##*.}"

docker cp "$old_worker:/app/backend/src/domoplanerFeed.ts" "$stage/domoplanerFeed.ts"
git diff "$release^" "$release" -- backend/src/domoplanerFeed.ts > "$stage/domoplaner.patch"
test -s "$stage/domoplaner.patch"
(
  cd "$stage"
  if ! git apply --unsafe-paths -p3 --reverse --check domoplaner.patch 2>/dev/null; then
    git apply --unsafe-paths -p3 domoplaner.patch
  fi
)
cat > "$stage/Dockerfile" <<'DOCKERFILE'
ARG LIVE_WORKER=alpine:3
FROM ${LIVE_WORKER}
COPY --chmod=0644 domoplanerFeed.ts /app/backend/src/
DOCKERFILE
printf '*\n!Dockerfile\n!domoplanerFeed.ts\n' > "$stage/.dockerignore"
previous_image="pulsedv-worker-gdc:before-${work##*.}"
docker tag "$old_image" "$previous_image"
docker build --build-arg "LIVE_WORKER=$previous_image" -t "$image" "$stage"

docker inspect "$old_worker" | python3 -c '
import json,sys,yaml
from pathlib import Path
container = json.load(sys.stdin)[0]
env = dict(item.split("=", 1) for item in container["Config"]["Env"] if "=" in item)
current = json.loads(env["PLAN7_APARTMENT_FEEDS"])
if not current or env.get("PLAN7_APARTMENT_FEEDS_ENABLED") != "true":
    raise SystemExit("В действующем worker не найдены включённые фиды")
stage = Path(sys.argv[1])
urls = (stage / "urls").read_text().splitlines()
if len(urls) != 2 or len(set(urls)) != 2:
    raise SystemExit("Нужны две разные ссылки")
specs = (("vdk26-fef513cc6f26", "Бронза", "621"), ("vdk26-3f6e1cee3e22", "Ривьера", "1350"))
pending = []
for (property_id, name, complex_id), url in zip(specs, urls):
    feed = {"propertyId": property_id, "projectName": name, "url": url,
            "domoplaner": {"complexId": complex_id, "firstImageIsPlan": True}}
    previous = next((item for item in current if item["propertyId"] == property_id), None)
    if previous and previous != feed:
        raise SystemExit(f"В worker уже настроен другой источник для {name}")
    if any(item["url"] == url and item["propertyId"] != property_id for item in current):
        raise SystemExit(f"URL {name} уже связан с другой карточкой")
    if previous is None:
        current.append(feed)
    pending.append(feed)

config = yaml.safe_load(Path(sys.argv[2]).read_text()) or {}
worker = config.setdefault("services", {}).setdefault("worker", {})
overrides = worker.get("environment") or {}
if isinstance(overrides, list):
    overrides = dict((item.split("=", 1) + [None])[:2] for item in overrides)
overrides["PLAN7_APARTMENT_FEEDS"] = json.dumps(current, ensure_ascii=False).replace("$", "$$")
overrides["PLAN7_APARTMENT_FEEDS_ENABLED"] = "true"
worker.update(image=sys.argv[3], environment=overrides)
(stage / "next.yaml").write_text(yaml.safe_dump(config, allow_unicode=True, sort_keys=False))
(stage / "preview.yaml").write_text(yaml.safe_dump({"services": {"worker": {"image": sys.argv[3]}}}))
(stage / "feeds.json").write_text(json.dumps({"pending": pending, "current": current}, ensure_ascii=False))
' "$stage" "$override" "$image"
rm "$stage/urls"

"${base[@]}" -f "$stage/next.yaml" config -q
"${compose[@]}" -f "$stage/preview.yaml" run -T --rm --no-deps worker node --import tsx --input-type=module -e '
  import {readFileSync} from "node:fs";
  import {parseFeedConfig, syncApartmentFeed} from "./backend/src/catalogFeed.ts";
  import {postgresDatabase} from "./backend/src/database.ts";
  const db = postgresDatabase(process.env.DATABASE_URL);
  try {
    const input = JSON.parse(readFileSync(0, "utf8"));
    parseFeedConfig(JSON.stringify(input.current));
    const feeds = parseFeedConfig(JSON.stringify(input.pending));
    const {rows: [view]} = await db.query("select pg_get_viewdef(\x27catalog_public_floorplans\x27::regclass, true) as definition");
    if (!view.definition.includes("finishType")) throw Error("В каталоге отсутствует отображение отделки из фида");
    for (const feed of feeds) {
      const {rows: [property]} = await db.query("select name, status from catalog_properties where id=$1", [feed.propertyId]);
      if (property?.name !== ("ЖК «" + feed.projectName + "»") || property.status !== "published")
        throw Error("Проверьте опубликованную карточку " + feed.projectName);
      console.log(feed.projectName, await syncApartmentFeed(db, feed));
    }
  } catch (error) {
    console.error(error.name === "ZodError" ? "Не прошла проверка формата фида или настроек" : error.message);
    process.exitCode = 1;
  } finally { await db.close(); }
' < "$stage/feeds.json"

install -m 0600 "$stage/next.yaml" "$override_temp"
mv -f "$override_temp" "$override"
if ! "${compose[@]}" up -d --no-deps --no-build --pull never --wait --wait-timeout 100 worker; then
  cp -p "$work/compose.override.before.yaml" "$override_temp"
  mv -f "$override_temp" "$override"
  "${compose[@]}" -f - up -d --no-deps --no-build --pull never --wait --wait-timeout 100 worker <<YAML
services:
  worker:
    image: $previous_image
YAML
  exit 1
fi

printf 'Резервная копия настроек: %s/compose.override.before.yaml\n' "$work"
for attempt in {1..15}; do
  if "${compose[@]}" exec -T worker node --import tsx --input-type=module -e '
    import {postgresDatabase} from "./backend/src/database.ts";
    const db = postgresDatabase(process.env.DATABASE_URL);
    try {
      const ids = ["vdk26-fef513cc6f26", "vdk26-3f6e1cee3e22"];
      const {rows} = await db.query(`select p.name, s.successful_at, s.error,
        count(a.id)::int as available,
        count(a.id) filter (where length(a.image_url) > 0)::int as drawings,
        count(a.id) filter (where a.apartment->>\x27finishType\x27 = \x27rough\x27)::int as rough,
        count(a.id) filter (where a.apartment->>\x27finishType\x27 = \x27white_box\x27)::int as white_box,
        count(a.id) filter (where a.apartment->>\x27finishType\x27 = \x27finished\x27)::int as finished
        from catalog_properties p left join catalog_feed_state s on s.property_id=p.id
        left join catalog_feed_apartments a on a.property_id=p.id and a.active
        where p.id=any($1::text[]) group by p.name,s.successful_at,s.error order by p.name`, [ids]);
      console.table(rows);
      if (rows.length !== ids.length || rows.some(row => !row.successful_at || row.error || !row.available || row.drawings !== row.available))
        process.exitCode = 1;
    } finally { await db.close(); }
  ' > "$work/status.txt" 2>&1; then
    cat "$work/status.txt"
    exit 0
  fi
  sleep 12
done
cat "$work/status.txt"
printf 'Worker запущен. Импорт обоих ЖК пока не подтверждён.\n' >&2
exit 1
