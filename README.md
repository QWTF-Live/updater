Build updater:

```
docker build --tag=updater .
```


Run updater:

```sh
docker run updater
```


Stop updater:

```sh
docker container ls
docker container stop <hash>
```


Deploy updater:

```sh
docker tag updater qwtflive/updater:latest
docker push qwtflive/updater:latest
```

Environment variables:

```
AWS_SECRET_ACCESS_KEY
AWS_ACCESS_KEY_ID
S3_DEMO_URI
S3_STATS_URI
TF_STATS_FILES_ADDRESS
TFL_DOMAIN
TFL_SECRET          shared host secret, sent as X-TFL-Secret with stats uploads and race claims
RACE_S3_URI         only to point race runs elsewhere (default s3://qwtflive-demos/race)
RACE_API_URL        only to point race claims elsewhere (default https://logs.qwtf.live)
```

It runs beside the game servers with the same `/srv` volume and acts only
when a shard writes something: `upload_ready` at a match or map end (stats,
demos, progs, maps), a race run's `.key` (push it), and `race/server` at a race
map start (push what is left, pull the boards). Any shard that writes
`race/server` is a race server; the id in it is the one its runs go up under.


Scratch:

```
no_players=$(qstat -qws sydney.fortressone.org | awk 'NR>1 {print $2;}')
[[ $no_players =~ ^0/ ]] && echo match
