# CI-only Manticore image: the engine bootstraps its own authentication from its
# entrypoint, so no proxy is needed in front of it. Never used in production.
#
# Pinned deliberately, never floated: CI must test against the same engine
# version production runs (dillix/manticore-docker). Bump both together.
FROM manticoresearch/manticore:29.0.2

LABEL org.opencontainers.image.title="manticore-ci"
# org.opencontainers.image.description is set in .github/workflows/publish.yml,
# not here — see the docker/metadata-action step's `labels:` input.
LABEL org.opencontainers.image.source="https://github.com/dillix/manticore-ci"
LABEL org.opencontainers.image.base.name="manticoresearch/manticore:29.0.2"
# For anyone inspecting the image: the published tag is plain semver and does
# not name the engine, so this label is how a pulled image says which engine it
# carries. The FROM line above is the source of truth; the publish workflow
# fails the build if the two disagree, so the duplication is a guard, not a
# hazard. Bump both together.
LABEL org.dillix.manticore-ci.engine-version="29.0.2"

# Baked in, not required from the caller: a GitLab CI service definition cannot
# easily pass environment, and an image whose whole purpose is authentication
# must not be startable without it. The config generator turns this into
# `auth = 1`. The entrypoint asserts the result rather than trusting it.
ENV searchd_auth=1

# Fixed, public, CI-only test credentials. They guard an ephemeral engine on a
# runner's internal job network for the lifetime of one job. Overridable, but
# the defaults are what CI uses. Values are validated by the entrypoint:
# [A-Za-z0-9_.-] only, password at least 8 characters.
ENV MC_CI_USER=drupal
ENV MC_CI_PASSWORD=ci-test-password

COPY --chmod=0755 ci-entrypoint.sh /usr/local/bin/ci-entrypoint.sh

# Documentation only; both are already exposed by the base image.
EXPOSE 9306 9308

ENTRYPOINT ["/usr/local/bin/ci-entrypoint.sh"]
# ENTRYPOINT resets the base image's CMD to null, so it is restated verbatim.
CMD ["searchd", "-c", "/etc/manticoresearch/manticore.conf.sh", "--nodetach"]
