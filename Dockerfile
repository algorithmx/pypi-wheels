FROM pypiserver/pypiserver:latest

# --- Logging ---------------------------------------------------------------
# The base image disables gunicorn's access log. Override its config so every
# request is written immediately to /data/logs/access.log (errors go to
# error.log). This file is loaded automatically at startup because the base
# image mounts /data/gunicorn.conf.py.
COPY gunicorn.conf.py /data/gunicorn.conf.py

# --- Entrypoint wrapper ----------------------------------------------------
# Does two things before handing off to the base image's entrypoint:
#   1. chowns /data/logs to the (non-root) pypiserver user so the host-owned
#      bind mount is writable (logging needs this);
#   2. injects --fallback-url from the FALLBACK_URL env var (tsinghua by
#      default) so torch/nvidia/pyg served locally fall through to the
#      upstream mirror for everything else.
COPY docker-entrypoint.sh /docker-entrypoint.sh
RUN chmod +x /docker-entrypoint.sh

# Default upstream mirror for packages not stocked locally. Override per
# environment by passing FALLBACK_URL to the container (e.g. the tsinghua or
# another regional mirror). An empty value disables the fallback entirely.
ENV FALLBACK_URL=https://pypi.tuna.tsinghua.edu.cn/simple

# The logs dir is normally created by the host bind mount, but create it too
# so the image also works without a mount (owning it to pypiserver, uid 9898).
RUN mkdir -p /data/logs && chown -R pypiserver:pypiserver /data/logs

EXPOSE 8080
VOLUME ["/data/packages", "/data/logs"]

ENTRYPOINT ["/docker-entrypoint.sh"]
# The invariant server command (package root, gunicorn backend) plus the
# upstream fallback and logging all live in the image, NOT here, so a
# `command:`/CMD override can only APPEND extra flags (e.g. --port) and can
# never silently drop the package root, the fallback, or the logging.
# Use FALLBACK_URL to point the fallback at a different mirror, or "" to
# disable it.
CMD []
