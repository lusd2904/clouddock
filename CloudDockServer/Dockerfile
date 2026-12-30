FROM node:22-alpine
WORKDIR /app
COPY package.json ./
RUN npm install --omit=dev --no-audit --no-fund
COPY src ./src
RUN mkdir -p /data/releases /app/data && chown -R node:node /app /data
ENV PORT=18180 \
    DATA_DIR=/data \
    NODE_ENV=production
USER node
EXPOSE 18180
CMD ["node", "src/server.mjs"]
