FROM nginx:stable-alpine@sha256:8eb04fe3b385090e9aa02961f77398ad09b6bf33ab07f6669a5bb7acce22c0d3
RUN rm /etc/nginx/conf.d/default.conf
COPY nginx-router.conf /etc/nginx/conf.d/default.conf
COPY index.html /usr/share/nginx/html/index.html
COPY cyd.svg    /usr/share/nginx/html/cyd.svg
COPY poe.jpg    /usr/share/nginx/html/poe.jpg
EXPOSE 80
