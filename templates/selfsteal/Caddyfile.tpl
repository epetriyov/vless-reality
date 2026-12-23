{
	email {$ACME_EMAIL}
	https_port {$SELF_STEAL_PORT}
	default_bind 127.0.0.1
	servers {
		protocols h1 h2
		listener_wrappers {
			proxy_protocol {
				allow 127.0.0.1/32
			}
			tls
		}
	}
	auto_https disable_redirects
	admin off
	log {
		output file /var/log/caddy/access.log {
			roll_size 10MB
			roll_keep 5
			roll_keep_for 720h
		}
		level ERROR
		format json
	}
}

http://{$SELF_STEAL_DOMAIN} {
	bind 0.0.0.0
	redir https://{$SELF_STEAL_DOMAIN}{uri} permanent
}

https://{$SELF_STEAL_DOMAIN} {
	# Сертификат LE только HTTP-01 на :80 (TLS-ALPN невозможен: 443 у Xray)
	tls {
		issuer acme {
			disable_tlsalpn_challenge
		}
	}
	header {
		-Server
		X-Content-Type-Options "nosniff"
		X-Frame-Options "SAMEORIGIN"
	}
	# ADR-007: XHTTP поверх обычного TLS. Без переменной -> недостижимый путь, а не "/"
	@xhttp path /{$RU_XHTTP_PATH:xhttp-path-not-configured} /{$RU_XHTTP_PATH:xhttp-path-not-configured}/*
	handle @xhttp {
		reverse_proxy h2c://127.0.0.1:3082 {
			flush_interval -1
			transport http {
				read_timeout 0
				write_timeout 0
			}
		}
	}
	@hidden path /404.html /*/geoip.dat
	handle @hidden {
		error 404
	}
	handle {
		encode gzip
		root * /var/www/html
		file_server
	}
	handle_errors {
		root * /var/www/html
		rewrite * /404.html
		file_server {
			status 404
		}
	}
}

# @@SUB_BEGIN
http://{$SUB_DOMAIN} {
	bind 0.0.0.0
	redir https://{$SUB_DOMAIN}{uri} permanent
}
https://{$SUB_DOMAIN} {
	tls {
		issuer acme {
			disable_tlsalpn_challenge
		}
	}
	# ADR-009: запасной XHTTP/TLS (хост RU XHTTP fb, SNI = sub-хост) приходит сюда. XHTTP-поток не сжимаем.
	@xhttp path /{$RU_XHTTP_PATH:xhttp-path-not-configured} /{$RU_XHTTP_PATH:xhttp-path-not-configured}/*
	@compress not path /{$RU_XHTTP_PATH:xhttp-path-not-configured} /{$RU_XHTTP_PATH:xhttp-path-not-configured}/*
	encode @compress gzip
	header {
		-Server
		X-Content-Type-Options "nosniff"
	}
	# Первым, до @geo/@subpage/файлов. Без буферизации, без таймаутов чтения.
	handle @xhttp {
		reverse_proxy h2c://127.0.0.1:3082 {
			flush_interval -1
			transport http {
				read_timeout 0
				write_timeout 0
			}
		}
	}
	# В sub-page уходят только подписка (shortUuid >= 6 символов), ассеты и статика; всё остальное, включая "/", - заглушка
	@subpage path_regexp subpage ^/([A-Za-z0-9_-]{6,}(/.*)?|assets/.+|locales/.+|[^/]+\.(png|ico|svg|webmanifest|json|js|css|woff2?))$
	# Тонкий geoip: /<GEO_TOKEN>/geoip.dat; токена в Caddyfile нет (это имя каталога в html/). Первым, иначе перехватит @subpage
	@geo path_regexp geo ^/[A-Za-z0-9_-]{32,}/geoip\.dat$
	handle @geo {
		root * /var/www/html
		header Cache-Control "no-store"
		file_server
	}
	@hidden path /404.html
	handle @hidden {
		error 404
	}
	@local {
		file {
			root /var/www/html
		}
		not path /404.html
	}
	handle @local {
		root * /var/www/html
		file_server
	}
	handle @subpage {
		reverse_proxy 127.0.0.1:3010
	}
	handle {
		root * /var/www/html
		file_server
	}
	handle_errors {
		root * /var/www/html
		rewrite * /404.html
		file_server {
			status 404
		}
	}
}

# @@SUB_END

# Любой другой SNI/IP на loopback-порту: внутренний сертификат, 204
:{$SELF_STEAL_PORT} {
	tls internal
	respond 204
	log off
}

# Прямой заход по IP на :80
:80 {
	bind 0.0.0.0
	respond 204
	log off
}
