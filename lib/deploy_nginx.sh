# deploy nginx config

deploy_nginx_config() { # DOMAIN= [EXTRA_DOMAINS=] HTTP_UNIX_SOCKET=|HTTP_PORT=

	local CSP_OPTIONS=(
default-src "${CSP_DEFAULT_SRC:-'self'};"
script-src  "${CSP_SCRIPT_SRC:-'self' 'unsafe-inline' 'unsafe-eval'};"
style-src   "${CSP_STYLE_SRC:-'self' 'unsafe-inline'};"
img-src     "${CSP_IMG_SRC:-'self' data:};"
font-src    "${CSP_FONT_SRC:-'self'};"
connect-src "${CSP_CONNECT_SRC:-'self' data:};"
base-uri    "${CSP_BASE_URI:-'self'};"
object-src  "${CSP_OBJECT_SRC:-'none'};"
media-src   "${CSP_MEDIA_SRC:-*};"
frame-src   "${CSP_FRAME_SRC:-'self'};"
child-src   "${CSP_CHILD_SRC:-'self'};"
frame-ancestors "${CSP_FRAME_ANCESTORS:-'self'};"
form-action "${CSP_FORM_ACTION:-'self'};"
worker-src  "${CSP_WORKER_SRC:-'self'};"
"upgrade-insecure-requests;"
"block-all-mixed-content;"
)

	[[ "$HTTP_PORT$HTTP_UNIX_SOCKET" ]] || die "HTTP_PORT or HTTP_UNIX_SOCKET required"
	[[ $HTTP_PORT        ]] && checkvars HTTP_PORT
	[[ $HTTP_UNIX_SOCKET ]] && checkvars HTTP_UNIX_SOCKET

	checkvars ACME_THUMBPRINT
	acme_domains; local domains=("${R1[@]}")

	local acme_location="\
	location ~ ^/\.well-known/acme-challenge/([-_a-zA-Z0-9]+)$ {
		default_type text/plain;
		return 200 \"\$1.$ACME_THUMBPRINT\";
	}
"

	local error_page="\
	error_page 502 503 504 /5xx.html;
	location /5xx.html {
		root /var/www/$DEPLOY;
	}
"

	# one server per app process: see deploy_app_services.
	deploy_app_services
	local servers # upstream server lines
	if [[ $HTTP_UNIX_SOCKET ]]; then
		local i
		for ((i = 1; i <= ${#R1[@]}; i++)); do
			servers+="	server unix:/run/$DEPLOY/http-$i.sock;
"
		done
	else
		servers="	server 127.0.0.1:$HTTP_PORT;
"
	fi

	local upstreams="\
upstream $DEPLOY {
$servers}

# a call lives in one app process's memory: send every request for a call id
# to the same process, and fail instead of trying another process.
upstream $DEPLOY-call {
	hash \$call_id;
$servers}
"

	local proxy_headers="\
		proxy_set_header Host              \$http_host;
		proxy_set_header X-Forwarded-Host  \$http_host;
		proxy_set_header X-Forwarded-For   \$remote_addr;
		proxy_set_header X-Forwarded-Port  \$server_port;
		proxy_set_header X-Forwarded-Proto \$scheme;
"

	local proxy_options="\
		proxy_pass http://$DEPLOY;
		proxy_http_version 1.1;
$proxy_headers"

	local proxy_nobuffer_options="\
		proxy_buffering off;
		proxy_cache off;
"

	local locations="\
	location / {
$proxy_options
$proxy_nobuffer_options
	}

	location ~ ^/call_signal/(?<call_id>[0-9]+)$ {
		proxy_pass http://$DEPLOY-call;
$proxy_headers
		proxy_http_version 1.1;
		proxy_set_header Upgrade           \$http_upgrade;
		proxy_set_header Connection        \"upgrade\";
		proxy_next_upstream off;
$proxy_nobuffer_options
	}

	location /rowset.events {
$proxy_options
$proxy_nobuffer_options
		proxy_read_timeout 1d;
	}

	location /api.txt {
$proxy_options
$proxy_nobuffer_options
	}
"

	local nginx_conf="\

# max time to receive full request headers, doesn't do much.
client_header_timeout 5s;

# max idle time between body recv() calls, doesn't do much.
client_body_timeout 5s;

$upstreams
server {
	listen 80;
	server_name ${domains[*]};

	location / {
		return 301 https://\$host\$request_uri;
	}

$error_page
$acme_location
}
"

	local DOMAIN key cer
	for DOMAIN in "${domains[@]}"; do
		acme_cert_keyfile; key=$R1
		acme_cert_cerfile; cer=$R1
		[[ -f $key && -f $cer ]] || {
			key=/etc/nginx/selfsigned.key
			cer=/etc/nginx/selfsigned.crt
		}
		nginx_conf+="\

server {
	listen 443 ssl;
	server_name $DOMAIN;
	client_max_body_size 4096m;

	ssl_protocols TLSv1.2 TLSv1.3;
	ssl_ciphers 'ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305:!3DES:!RC4:!MD5:!ADH:!AECDH';
	ssl_prefer_server_ciphers on;
	ssl_session_cache shared:SSL:10m;
	ssl_session_timeout 4h;
	ssl_session_tickets on;
	ssl_certificate      $cer;
	ssl_certificate_key  $key;
	ssl_dhparam          /etc/nginx/dhparam.pem;

	# add security-related headers

	# HSTS with preloading to google. Another amazing tech from the web people.
	add_header Strict-Transport-Security \"max-age=63072000; includeSubDomains; preload\" always;

	# prevent clickjacking by <iframe>
	add_header X-Frame-Options DENY;

	# limit referer
	add_header Referrer-Policy strict-origin-when-cross-origin;

	# block heuristic MIME-type sniffing by browsers.
	add_header X-Content-Type-Options nosniff;

	# prevent XSS if web app is injectable.
	add_header Content-Security-Policy \"${CSP_OPTIONS[*]}\" always;

	# NOTE: nginx nested locations don't inherit proxy options, so we copy-paste them!

$locations
$error_page
$acme_location
}
"
	done

	save "$nginx_conf" /etc/nginx/sites-enabled/$DEPLOY
}

deploy_nginx_copy_5xx_html() {
	checkvars DEPLOY APP_SUBDIR
	local src=/home/$DEPLOY/app/$APP_SUBDIR/www/5xx.html
	local dst=/var/www/$DEPLOY/5xx.html
	if [[ -f $src ]]; then
		cp_file $src $dst
	else
		save "Server down!" $dst
	fi
}

deploy_nginx_config_reload() {
	deploy_nginx_config
	nginx_reload
}

deploy_nginx_issue_certs() {
	deploy_nginx_config_reload
	local failed=0
	each_acme_domain acme_cert_issue "$@" || failed=1
	deploy_nginx_config_reload
	return $failed
}

deploy_nginx_renew_certs() {
	local failed=0
	each_acme_domain acme_cert_renew "$@" || failed=1
	nginx_reload
	return $failed
}

deploy_preinstall_nginx() {
	[[ $DOMAIN ]] || return 0
	acme_certs_restore
}

deploy_install_nginx() {
	[[ $HTTP_PORT || $HTTP_UNIX_SOCKET ]] || return 0
	[[ $DOMAIN ]] || return 0

	deploy_nginx_copy_5xx_html
	if [[ $NOSSL ]]; then
		deploy_nginx_config_reload
	else
		deploy_nginx_issue_certs
	fi
}

deploy_uninstall_nginx() {
	rm_file /etc/nginx/sites-enabled/$DEPLOY
	rm_dir /var/www/$DEPLOY
}

deploy_rename_nginx() {
	local DIR=/etc/nginx/sites-enabled
	mv_file $DIR/$DEPLOY $DIR/$DEPLOY1
	local DIR=/var/www
	mv_dir $DIR/$DEPLOY $DIR/$DEPLOY1
}
