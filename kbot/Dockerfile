# syntax=docker/dockerfile:1
#
# kbot image: the GroupOffice development image plus Claude Code, git and jq.
#
# "base" is not a registry image. compose.override.yaml (copied from
# kbot/compose.override.yaml.example) passes it as an additional build context
# that points to the service "groupoffice-base", which builds the normal dev
# Dockerfile (groupoffice/testing.Dockerfile for master). So a plain
# `docker compose build` builds the dev image first and this image on top of it,
# and the dev Dockerfiles stay unchanged.
FROM base

# UID and GID of the host user that owns the checkout (src/master). www-data
# gets these IDs, so files and commits made in the container belong to that
# user on the host, and host git doesn't complain about dubious ownership.
ARG KBOT_UID=1000
ARG KBOT_GID=1000
# Claude Code version for the native installer: stable, latest or a version
# number. Updates happen by rebuilding the image, never in the container.
ARG CLAUDE_VERSION=stable

USER root

RUN apt-get update \
	&& apt-get install -y --no-install-recommends git jq \
	&& rm -rf /var/lib/apt/lists/*

# Move www-data to the host user's IDs and give it a home for Claude Code's
# state. -o allows IDs that already exist in Debian (GID 20 is "dialout", for
# example). Files that belonged to the old IDs (33) are handed over, so
# Apache, sessions, logs and /var/lib/groupoffice keep working. Volumes are not
# mounted during the build; for existing volumes see kbot/README.md.
RUN set -eux; \
	old_uid="$(id -u www-data)"; old_gid="$(id -g www-data)"; \
	groupmod -o -g "$KBOT_GID" www-data; \
	usermod -o -u "$KBOT_UID" -g "$KBOT_GID" -d /home/kbot -s /bin/bash www-data; \
	if [ "$old_uid" != "$KBOT_UID" ]; then \
		find / -xdev \( -path /proc -o -path /sys -o -path /usr/local/share/src \) -prune \
			-o -uid "$old_uid" -exec chown -h "$KBOT_UID" {} +; \
	fi; \
	if [ "$old_gid" != "$KBOT_GID" ]; then \
		find / -xdev \( -path /proc -o -path /sys -o -path /usr/local/share/src \) -prune \
			-o -gid "$old_gid" -exec chgrp -h "$KBOT_GID" {} +; \
	fi; \
	install -d -o www-data -g www-data -m 700 /home/kbot /home/kbot/.kbot-secrets

# Updates happen by rebuilding the image. This is also set per session in
# kbot-session, but setting it here covers `claude` started by hand.
ENV DISABLE_AUTOUPDATER=1

# Native installer, as www-data, into /home/kbot/.local. Don't mount a volume
# on /home/kbot: it would hide the binary of a newer image after a rebuild.
USER www-data
RUN curl -fsSL https://claude.ai/install.sh | bash -s "$CLAUDE_VERSION" \
	&& /home/kbot/.local/bin/claude --version
USER root
RUN ln -s /home/kbot/.local/bin/claude /usr/local/bin/claude

# Session script, and the allow and deny rules as managed settings. Managed
# settings rank above user settings and --settings, and with
# allowManagedPermissionRulesOnly they are the only source of permission rules.
# Both files are root-owned, so a session (www-data) can't change them. Create
# /etc/claude-code first: COPY --chmod would otherwise give the new directory
# mode 644 as well.
RUN install -d -m 755 /etc/claude-code
COPY --chmod=755 kbot-session.sh /usr/local/bin/kbot-session
COPY --chmod=644 managed-settings.json /etc/claude-code/managed-settings.json
# JSON Schema of the session result (--json-schema in kbot-session)
RUN install -d -m 755 /usr/local/share/kbot
COPY --chmod=644 result-schema.json /usr/local/share/kbot/result-schema.json
# PreToolUse hook that denies git push, remote and config (managed-settings.json)
COPY --chmod=644 git-guard.php /usr/local/share/kbot/git-guard.php

# Runs the first build as www-data, then the dev entrypoint as before.
# Setting ENTRYPOINT resets the inherited CMD, so CMD is repeated.
COPY --chmod=755 entrypoint.sh /usr/local/bin/kbot-entrypoint.sh
ENTRYPOINT ["kbot-entrypoint.sh"]
CMD ["apache2-foreground"]
