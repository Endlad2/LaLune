FROM ghcr.io/cirruslabs/flutter:3.38.7 AS web
WORKDIR /src
COPY pubspec.yaml pubspec.lock ./
RUN flutter pub get
COPY lib lib
COPY web web
RUN flutter build web --release --no-web-resources-cdn

FROM python:3.13-slim
WORKDIR /app
COPY server/requirements.txt ./
RUN pip install --no-cache-dir -r requirements.txt && mkdir /data && chown 10001:10001 /data
COPY server/panel.py server/host_info.py ./
COPY --from=web /src/build/web /app/web
USER 10001:10001
VOLUME ["/data"]
EXPOSE 8080
HEALTHCHECK --interval=10s --timeout=3s CMD ["python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8080/health', timeout=2).close()"]
CMD ["python", "panel.py"]
