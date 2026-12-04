FROM debian:bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends curl ca-certificates && rm -rf /var/lib/apt/lists/*
RUN useradd -m app && echo probe > /home/app/probe.txt
USER app
CMD ["cat", "/home/app/probe.txt"]
