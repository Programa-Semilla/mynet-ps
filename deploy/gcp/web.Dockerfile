# The ingress container of the Cloud Run service: Caddy serving the attendee and admin builds
# and proxying /api to the API container beside it (deploy/gcp/Caddyfile).
#
# Build context is the repository root. PUSH_VAPID_PUBLIC_KEY is baked into the attendee build
# (it is public by design); empty builds the client without notifications.
FROM mirror.gcr.io/library/node:22-slim AS build
ENV PNPM_HOME=/pnpm
ENV PATH=$PNPM_HOME:$PATH
RUN corepack enable
WORKDIR /app
COPY . .
RUN pnpm install --frozen-lockfile
ARG PUSH_VAPID_PUBLIC_KEY=""
RUN VITE_UAT_MARKER=false VITE_API_BASE_URL=/api PUSH_VAPID_PUBLIC_KEY="$PUSH_VAPID_PUBLIC_KEY" \
      pnpm --filter @mynet/web build \
 && VITE_API_BASE_URL=/api pnpm --filter @mynet/admin build

FROM mirror.gcr.io/library/caddy:2.10-alpine
COPY deploy/gcp/Caddyfile /etc/caddy/Caddyfile
COPY deploy/vm/maintenance/index.html /srv/maintenance/index.html
COPY --from=build /app/apps/web/dist /srv/web
COPY --from=build /app/apps/admin/dist /srv/admin
