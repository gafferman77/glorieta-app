FROM denoland/deno:2.5.6
WORKDIR /app
COPY . .
RUN deno cache roots/server.ts
CMD ["run", "--allow-env=GLORIETA_ORIGIN,GLORIETA_POSTGREST", "--allow-net=0.0.0.0:8080,glorieta-rest:3000", "--allow-read=/app,/photos,/run/photo-signing-key", "--allow-write=/photos", "roots/server.ts"]
