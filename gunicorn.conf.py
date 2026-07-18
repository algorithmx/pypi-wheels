"""Custom gunicorn config for the pypi mirror.

The base pypiserver image ships with accesslog disabled and errorlog sent to
stdout. We enable both, writing to real files under /data/logs so that every
client request is recorded live and persists across container restarts.

This file is loaded automatically by the base image because it mounts
/data/gunicorn.conf.py into the container at startup.
"""

# pylint: disable=invalid-name

# "-" would log to stdout; a path writes to a file so logs survive restarts.
accesslog = "/data/logs/access.log"
errorlog = "/data/logs/error.log"

loglevel = "info"

preload_app = True
workers = 1
worker_class = "gevent"
