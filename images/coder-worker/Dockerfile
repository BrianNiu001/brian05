FROM ghcr.io/openclaw/openclaw:latest

USER root

# Install opencode dependencies
RUN apt-get update && apt-get install -y --no-install-recommends \
    curl \
    git \
    ca-certificates \
  && rm -rf /var/lib/apt/lists/*

# Install opencode
RUN curl -fsSL https://opencode.ai/install | bash \
  && mv /root/.local/bin/opencode /usr/local/bin/opencode 2>/dev/null || true

# Configure git for automated commits
RUN git config --system user.name "coder-worker" \
  && git config --system user.email "coder-worker@openclaw.local"

USER openclaw

# Entrypoint starts opencode serve in background, then launches openclaw
COPY entrypoint.sh /usr/local/bin/entrypoint.sh

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
