ARG NODE=26

FROM node:${NODE}-alpine AS build
WORKDIR /src
COPY package.json package-lock.json ./
RUN npm ci --no-fund --no-audit
COPY tsconfig.json ./
COPY src src
COPY examples examples
COPY public public
RUN npm run build

FROM nginxinc/nginx-unprivileged:1.30.6-alpine
COPY --from=build /src/dist /usr/share/nginx/html
EXPOSE 8080
