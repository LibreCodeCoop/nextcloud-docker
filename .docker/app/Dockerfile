ARG NEXTCLOUD_BASE_IMAGE=nextcloud:stable-fpm
ARG NEXTCLOUD_SOURCE=release

FROM mlocati/php-extension-installer:2.12.1 AS php-extension-installer

FROM ${NEXTCLOUD_BASE_IMAGE} AS release

FROM ${NEXTCLOUD_BASE_IMAGE} AS daily
ARG NEXTCLOUD_DAILY_URL
ARG NEXTCLOUD_DAILY_SHA512
COPY fetch-nextcloud-daily.sh /tmp/fetch-nextcloud-daily.sh
RUN set -eux; \
    sh /tmp/fetch-nextcloud-daily.sh "${NEXTCLOUD_DAILY_URL}" "${NEXTCLOUD_DAILY_SHA512}" /tmp/nextcloud-daily.tar.bz2; \
    rm -rf /usr/src/nextcloud; \
    tar -xjf /tmp/nextcloud-daily.tar.bz2 -C /usr/src/; \
    rm -f /tmp/nextcloud-daily.tar.bz2 /tmp/fetch-nextcloud-daily.sh; \
    rm -rf /usr/src/nextcloud/updater; \
    mkdir -p /usr/src/nextcloud/data /usr/src/nextcloud/custom_apps; \
    chmod +x /usr/src/nextcloud/occ

FROM ${NEXTCLOUD_SOURCE} AS runtime

RUN apt-get update \
    && apt-get upgrade -y \
    && apt-get install -y --no-install-recommends \
        locales \
        poppler-utils \
        ocrmypdf \
    && sed -i -e 's/# en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen \
    && locale-gen \
    && rm -rf /var/lib/apt/lists/*

ENV LANG=en_US.UTF-8
ENV LANGUAGE=en_US:en
ENV LC_ALL=en_US.UTF-8

COPY --from=php-extension-installer /usr/bin/install-php-extensions /usr/local/bin/install-php-extensions
RUN install-php-extensions \
        bz2 \
    && rm /usr/local/bin/install-php-extensions

COPY config/php.ini /usr/local/etc/php/conf.d/
