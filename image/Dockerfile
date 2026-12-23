# The spawner's container image: Teleport's tsh client, copied from the
# official image, plus the three scripts that call it. No download or
# package-manager step at run time — everything needed is already in the
# image. Built by .github/workflows/image.yaml with this repo's root as the
# build context, so it can copy spawner/*.sh.
FROM public.ecr.aws/gravitational/teleport-distroless:19.1.0 AS teleport

FROM debian:trixie-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends jq ca-certificates tini \
 && rm -rf /var/lib/apt/lists/*
COPY --from=teleport /usr/local/bin/tsh /usr/local/bin/tsh
COPY spawner/poll-pagerduty.sh spawner/watch-approved.sh spawner/apply-fix.sh /usr/local/bin/
RUN chmod +x /usr/local/bin/poll-pagerduty.sh /usr/local/bin/watch-approved.sh /usr/local/bin/apply-fix.sh
# tsh looks up the running UID in the user database for its own profile
# directory; with none, that lookup fails outright ("unknown userid"),
# independent of $HOME. Give the non-root UID an entry instead of running
# as root.
RUN echo "tsh:x:65532:65532::/shared:/sbin/nologin" >> /etc/passwd
USER 65532:65532
# Without a real init process, a script run directly as PID 1 doesn't get
# normal signal handling — observed live as tsh's own failure path (a
# non-interactive relogin attempt) taking the whole container down instead
# of just returning a non-zero exit code to the caller.
ENTRYPOINT ["/usr/bin/tini", "--"]
