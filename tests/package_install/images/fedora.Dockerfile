FROM fedora:latest
RUN dnf install -y systemd polkit procps-ng shadow-utils util-linux \
 && dnf clean all
ENV container=docker
STOPSIGNAL SIGRTMIN+3
CMD ["/usr/lib/systemd/systemd"]
