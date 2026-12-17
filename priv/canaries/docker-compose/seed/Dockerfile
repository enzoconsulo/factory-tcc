FROM node:22 AS build
WORKDIR /app
COPY package.json package-lock.json ./
RUN npm install
COPY . .
RUN npm run build
USER node

FROM node:22
WORKDIR /app
COPY --from=build /app .
EXPOSE 3000
CMD ["node", "dist/server.js"]
