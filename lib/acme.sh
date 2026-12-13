# acme.sh install and running

ACME_DIR=/root/.acme.sh.etc
ACME_EMAIL=cosmin.apreutesei@gmail.com

preinstall_acme() {
	acme_ca_upload
}

install_acme() {
	say "Installing acme.sh ..."

	# install acme.sh to auto-renew SSL certs.
	must curl -sSL https://get.acme.sh | must sh \
		-s email=$ACME_EMAIL \
		--nocron \
		--config-home $ACME_DIR

	# ZeroSSL is the default but it's very slow, so we're switching back to LE.
	acme_sh --set-default-ca --server letsencrypt

	save "\
#!/bin/sh
/root/.acme.sh/acme.sh --cron --home /root/.acme.sh --config-home $ACME_DIR >/dev/null 2>&1
nginx -s reload
" /etc/cron.daily/acme root 755

	say "acme.sh install done."
}

version_acme() {
	/root/.acme.sh/acme.sh -v | tail -1
}

acme_sh() {
	local cmd_args="/root/.acme.sh/acme.sh --config-home $ACME_DIR"
	run $cmd_args "$@"; local ret=$?
	# skipping gets exit code 2.
	[[ $ret == 0 || $ret == 2 ]] || die "$cmd_args $@ [$ret]"
}

acme_cert_keyfile() { R1=$ACME_DIR/${DOMAIN}_ecc/$DOMAIN.key; }
acme_cert_cerfile() { R1=$ACME_DIR/${DOMAIN}_ecc/fullchain.cer; }

acme_domains() { # DOMAIN= [EXTRA_DOMAINS=] -> R1=(domain ...)
	checkvars DOMAIN
	local domain label='[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?'
	local -A seen=()
	R1=()
	for domain in "$DOMAIN" $EXTRA_DOMAINS; do
		[[ $domain =~ ^$label(\.$label)*$ ]] || die "Invalid hostname: '$domain'"
		[[ ! ${seen[${domain,,}]} ]] || die "Repeated hostname: '$domain'"
		seen[${domain,,}]=1
		R1+=("$domain")
	done
}

each_acme_domain() { # COMMAND [ARGS...]
	acme_domains; local domains=("${R1[@]}")
	local domain failed=0
	# A certificate command can exit on failure. Continue with the next hostname.
	for domain in "${domains[@]}"; do
		(DOMAIN=$domain "$@") || failed=1
	done
	return $failed
}

acme_ca_upload() {
	checkvars MACHINE
	SRC_DIR=/root/mm/var/./.acme.sh.etc/ca            DST_DIR=/root DST_MACHINE=$MACHINE rsync_dir
	SRC_DIR=/root/mm/var/./.acme.sh.etc/account.conf  DST_DIR=/root DST_MACHINE=$MACHINE rsync_dir
}

acme_cert_issue() { # DOMAIN=
	checkvars DOMAIN
	say "Issuing SSL certificate for domain: '$DOMAIN' ... "
	acme_sh --issue -d $DOMAIN --stateless --keylength ec-384 "$@"
}

acme_cert_renew() { # DOMAIN=
	checkvars DOMAIN
	say "Renewing SSL certificate for domain: '$DOMAIN' ... "
	acme_sh --renew -d $DOMAIN "$@"
}

acme_cert_backup() {
	checkvars DEPLOY DOMAIN
	check_machine $MACHINE
	local d=.acme.sh.etc/${DOMAIN}_ecc
	SRC_DIR=/root/./$d DST_DIR=/root/mm/var SRC_MACHINE=$MACHINE rsync_dir
}

acme_cert_restore() { # DOMAIN=
	checkvars MACHINE DOMAIN
	check_machine $MACHINE
	local d=.acme.sh.etc/${DOMAIN}_ecc
	[[ $(ssh_script "[[ -d /root/$d ]] && echo yes || true") == yes ]] && {
		say "Not uploading SSL certificate: dir '/root/$d' already present."
		return 0
	}
	SRC_DIR=/root/mm/var/./$d DST_DIR=/root DST_MACHINE=$MACHINE rsync_dir
}

acme_certs_restore() {
	must md_var DOMAIN; local DOMAIN=$R1
	md_var EXTRA_DOMAINS; local EXTRA_DOMAINS=$R1
	each_acme_domain acme_cert_restore
}
