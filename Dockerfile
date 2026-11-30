FROM ubuntu:24.04
# AWS CLI v2: race.sh needs put-object --if-none-match, which the last
# CLI for Python 3.6 predates.
ARG AWSCLI_VERSION=2.42.5
WORKDIR /updater
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
    ca-certificates \
    inotify-tools \
    curl \
    unzip \
 && rm -rf /var/lib/apt/lists/* \
 && curl -sSo /tmp/awscliv2.zip \
    "https://awscli.amazonaws.com/awscli-exe-linux-$(uname -m)-${AWSCLI_VERSION}.zip" \
 && unzip -q /tmp/awscliv2.zip -d /tmp \
 && /tmp/aws/install \
 && rm -rf /tmp/aws /tmp/awscliv2.zip
COPY file_placeholders/ /updater/
COPY entrypoint.sh /updater
COPY sync.sh /updater
COPY cf-ddns.sh /updater
COPY race.sh /updater
CMD ["./entrypoint.sh"]
