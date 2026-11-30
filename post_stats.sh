#!/bin/bash

# The secret goes on stdin, never in argv.
curl -X POST -H @- -d @"$1" "https://logs.qwtf.live/api/upload_stats" <<<"X-TFL-Secret: ${TFL_SECRET}"
