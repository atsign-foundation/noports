FROM nginx:stable-alpine@sha256:83cc137be6094da4a311e2882a048eb15d463ff06250f4c05dd611d27468bdce
RUN rm /etc/nginx/conf.d/default.conf
COPY nginx-router.conf /etc/nginx/conf.d/default.conf
COPY index.html /usr/share/nginx/html/index.html
COPY cyd.svg    /usr/share/nginx/html/cyd.svg
COPY poe.jpg    /usr/share/nginx/html/poe.jpg
EXPOSE 80
