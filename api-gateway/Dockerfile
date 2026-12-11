# nginx-unprivileged runs as uid 101, not root (#134). It listens on 8080
# and keeps its pid file and temp paths under /tmp, and the stock
# entrypoint's envsubst step can still write /etc/nginx/conf.d.
FROM nginxinc/nginx-unprivileged:stable-alpine

# The stock entrypoint processes docker-entrypoint.d/* in lexical order and
# *sources* executable *.envsh files: 15-encode-basic-auth.envsh exports
# API_AUTH_B64 before 20-envsubst-on-templates.sh renders
# templates/default.conf.template into /etc/nginx/conf.d/default.conf.
COPY docker-entrypoint.d/15-encode-basic-auth.envsh /docker-entrypoint.d/
COPY templates/default.conf.template /etc/nginx/templates/

# COPY leaves the file owned by root, so the chmod needs root too.
USER root
RUN chmod +x /docker-entrypoint.d/15-encode-basic-auth.envsh
USER 101

EXPOSE 8080
