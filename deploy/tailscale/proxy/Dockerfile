# Lets Tinkeeper reach Open Food Facts, and little else, see README.md.
FROM alpine:3.23
RUN apk add --no-cache tinyproxy
COPY tinyproxy.conf allowed /etc/tinyproxy/
USER tinyproxy
CMD ["tinyproxy", "-d", "-c", "/etc/tinyproxy/tinyproxy.conf"]
