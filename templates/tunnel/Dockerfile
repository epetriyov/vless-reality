FROM alpine:3.20
# uid 65532: заведомо не совпадает с uid первого (админского) пользователя хоста; ключ принадлежит этому uid
RUN apk add --no-cache openssh-client && adduser -D -u 65532 tun
USER tun
