FROM ubuntu:24.04
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates \
    && rm -rf /var/lib/apt/lists/*
COPY outlet-task-container /usr/local/bin/outlet-task-container
RUN outlet-task-container --help >/dev/null
ENTRYPOINT ["/usr/local/bin/outlet-task-container"]
