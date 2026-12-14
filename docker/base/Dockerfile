ARG RUBY_VERSION=3.4.13
ARG DISTRO=bookworm

FROM ruby:${RUBY_VERSION}-${DISTRO}

# Debian ships one Java LTS per release (bookworm: 17, trixie: 21), so override
# this when building for another distro, e.g. openjdk-21-jre-headless for trixie.
ARG JAVA_PACKAGE=openjdk-17-jre-headless

RUN apt-get update && apt-get install -y --no-install-recommends \
    build-essential \
    git \
    libxml2 \
    libxslt-dev \
    libxslt1-dev \
    ${JAVA_PACKAGE} \
    raptor2-utils \
    zlib1g-dev \
    && rm -rf /var/lib/apt/lists/*

# Fail the build if JAVA_PACKAGE was empty or did not provide a JRE.
RUN java -version

WORKDIR /app

RUN gem update --system
RUN bundle config set --global no-document 'true'
