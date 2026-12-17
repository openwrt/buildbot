This test connects a worker from the buildworker image to a buildmaster from
the buildmaster image and runs a small build with the kinds of steps phase1
and phase2 use. It catches worker image problems that only show up when the
worker runs commands, such as missing tools or Python modules removed from
the standard library.

The master runs the minimal config in tests/e2e/master.cfg instead of the
phase1/phase2 configs, which need the OpenWrt sources and real upload
targets.

  $ docker network create smoke-net > /dev/null

  $ docker run --detach --rm --name smoke-master --network smoke-net \
  >   --user buildbot --entrypoint /bin/sh \
  >   --volume "$TESTDIR/../../e2e:/smoke:ro" \
  >   local/master -c 'cd /master &&
  >     /opt/venv/bin/buildbot create-master --config=/smoke/master.cfg . > /dev/null &&
  >     exec /opt/venv/bin/buildbot start --nodaemon .' > /dev/null

  $ docker run --detach --rm --name smoke-worker --network smoke-net \
  >   --env BUILDWORKER_MASTER=smoke-master:9989 \
  >   --env BUILDWORKER_NAME=smoke-worker \
  >   --env BUILDWORKER_PASSWORD=smoke \
  >   local/worker > /dev/null

Force a build and wait for it. Every step must succeed; on failure the
helper prints the logs of the failed steps.

  $ docker exec smoke-master /opt/venv/bin/python /smoke/run-build.py http://localhost:8010 300
  worker_preparation: success
  argv: success
  shell: success
  setprop: success
  useprop: success
  filedownload: success
  stringdownload: success
  fileupload: success
  tools: success

  $ docker rm --force smoke-master smoke-worker > /dev/null
  $ docker network rm smoke-net > /dev/null
