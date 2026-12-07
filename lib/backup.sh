# backup lib: backup account that deploys push their backups to, and their keys.

is_backup_timestamp() {
	[[ $1 =~ ^[0-9]{4}(-[0-9]{2}){5}$ ]]
}

check_backup_timestamp() {
	is_backup_timestamp "$1" || die "Expected a backup timestamp (yyyy-mm-dd-hh-mm-ss)"
}

deploy_backups_dir() { # DEPLOY= APP_SUBDIR -> R1
	R1=/home/$DEPLOY/app/$1/var/backups
}

# backup account module ------------------------------------------------------

install_backup_user() {
	checkvars BACKUP_QUOTA_GB
	local retention_age
	printf -v retention_age '%q' "${BACKUP_MIN_RETENTION_DAYS:-7} days ago"
	user_create mm_backup
	HOME=/home/mm_backup USER=mm_backup ssh_mk_config_dir
	must touch /home/mm_backup/.ssh/authorized_keys
	# Accept rsync pushes into new timestamp dirs, with an optional backup due
	# time. Delete backups older than the minimum retention age while over quota,
	# link unchanged files to the latest backup, and publish with an atomic rename.
	save '#!/bin/bash
'"$(declare -f is_backup_timestamp)"'
quota_kb='$(( BACKUP_QUOTA_GB * 1024 * 1024 ))'
cd /home/mm_backup/$1 || exit 1
read -r command server args <<< "$SSH_ORIGINAL_COMMAND"
due=
if [[ $server == --next-backup-due=* ]]; then
	due=${server#--next-backup-due=}
	if [[ ! $due =~ ^[1-9][0-9]{0,11}$ ]]; then
		printf "%s\n" "Expected a Unix timestamp in --next-backup-due." >&2
		exit 1
	fi
	read -r server args <<< "$args"
fi
read -r flags dot dir more <<< "$args"
ts=${dir%/}
flags_re="^-[crltz]+e\.[a-zA-Z]+$"
if [[ $command != rsync || $server != --server || $dot != . || $more \
	|| ! $flags =~ $flags_re ]] || ! is_backup_timestamp "$ts"
then
	printf "%s\n" "Only rsync push into a timestamp dir is allowed." >&2
	exit 1
fi

save_backup_due() {
	[[ $due ]] || return 0
	local file
	file=$(mktemp next_backup_due.XXXXXXXX) || return 1
	trap "rm -f -- $file" EXIT
	printf "%s\n" "$due" > "$file" && mv -fT -- "$file" next_backup_due
}

if [[ -e $ts ]]; then
	save_backup_due || exit
	sync -f . || exit
	printf "%s\n" "MM_BACKUP_EXISTS" >&2
	exit 1
fi

shopt -s nullglob
backups=()
for d in */; do
	d=${d%/}
	is_backup_timestamp "$d" && backups+=($d)
done

min_ts=$(date -u -d '"$retention_age"' +%Y-%m-%d-%H-%M-%S)
used_kb=$(du -sk . | cut -f1)
i=0
while (( used_kb > quota_kb )) && [[ ${backups[i]} && ${backups[i]} < $min_ts ]]; do
	mv -T ${backups[i]} ${backups[i]}~delete
	rm -rf ${backups[i]}~delete
	used_kb=$(du -sk . | cut -f1)
	i=$((i + 1))
done
if (( used_kb > quota_kb )); then
	printf "%s\n" "Backup quota exceeded." >&2
	exit 1
fi

latest=
(( i < ${#backups[@]} )) && latest=${backups[-1]}
stage=$ts~$$
trap "rm -rf $stage" EXIT
rsync --server $flags --munge-links ${latest:+--link-dest=../$latest} . $stage/ || exit
mv -T $stage $ts || exit
save_backup_due || exit
sync -f .
' /home/mm_backup/push root 755
}

# Keep keys for the listed deploys and install a replacement if provided.
backup_user_update_keys() { # "DEPLOY1 ..." [DEPLOY "PUBKEY"]
	local -A deploys # {deploy -> 1}
	to_keys deploys $1
	local deploy=$2 pubkey=$3
	if [[ $deploy ]]; then
		checkvars deploy pubkey-
		local dir=/home/mm_backup/$deploy
		must mkdir -p $dir
		must chown mm_backup:mm_backup $dir
		must chmod 700 $dir
	fi
	local file=/home/mm_backup/.ssh/authorized_keys
	local s= line key_deploy
	while IFS= read -r line; do
		key_deploy=${line##* }
		[[ ${deploys[$key_deploy]} && $key_deploy != "$deploy" ]] || continue
		s+="$line"$'\n'
	done < $file
	if [[ $deploy && ${deploys[$deploy]} ]]; then
		s+="restrict,command=\"/home/mm_backup/push $deploy\" $pubkey"$'\n'
	fi
	save "$s" $file
}

# deploy backup keys ---------------------------------------------------------

# Update keys on a backup machine for the deploys that back up there.
backup_keys_update() { # MACHINE= [DEPLOY "PUBKEY"]
	checkvars MACHINE
	INACTIVE=1 active_deploys; local all_deploys=$R1
	local deploys= deploy m # deploys that back up to MACHINE
	for deploy in $all_deploys; do
		DEPLOY=$deploy md_var backup_machines
		for m in $R1; do
			[[ $m == $MACHINE ]] && deploys+=" $deploy"
		done
	done
	must ssh_script backup_user_update_keys "$deploys" "$@"
}

# runs as the deploy user: replace the key pair and ssh files in the app's var dir.
_backup_key_gen() { # "HOSTS_CONFIG" "KNOWN_HOSTS"
	local hosts_config=$1 known_hosts=$2
	local dir=/home/$DEPLOY/app/$APP_SUBDIR/var/mm_backup # backup ssh files dir
	rm_dir $dir
	must mkdir -m 700 $dir
	must ssh-keygen -q -t ed25519 -N '' -C $DEPLOY -f $dir/key
	save "$known_hosts" $dir/known_hosts
	# braces needed: the line continuation joins the var name with "Host".
	save "${hosts_config}\
Host *
  User mm_backup
  IdentityFile var/mm_backup/key
  UserKnownHostsFile var/mm_backup/known_hosts
  ConnectTimeout 10
  BatchMode yes
" $dir/ssh_config
	must catfile $dir/key.pub; local pubkey=$R1
	rm_file $dir/key.pub
	printf "%s\n" "$pubkey"
}

# make a new backup key for a deploy, authorize it on the deploy's backup
# machines and remove the keys of deploys that don't back up there anymore.
backup_key_gen() { # DEPLOY= MACHINE=
	checkvars DEPLOY MACHINE
	must md_var backup_machines; local backup_machines=$R1
	local hosts_config= known_hosts= # ssh config entries and host keys of backup machines
	local backup_machine
	for backup_machine in $backup_machines; do
		must ssh_hostkey $backup_machine
		known_hosts+="$backup_machine ${R1#* }"$'\n'
		DEPLOY= MACHINE=$backup_machine must md_var public_ip; local host=$R1
		DEPLOY= MACHINE=$backup_machine md_var public_port_ssh; local port=$R1
		hosts_config+="\
Host $backup_machine
  HostName $host
  ${port:+Port $port}
  HostKeyAlias $backup_machine
"
	done
	local pubkey
	pubkey=$(AS_DEPLOY=1 md_ssh_script _backup_key_gen "$hosts_config" "$known_hosts") \
		|| die "_backup_key_gen [$?]"
	for backup_machine in $backup_machines; do
		MACHINE=$backup_machine backup_keys_update "$DEPLOY" "$pubkey"
	done
}

# backup import ---------------------------------------------------------------

_backup_import_mkdir() { # BACKUPS_DIR STAGE
	local var_dir=${1%/*}
	[[ -d $var_dir ]] || die "Deploy var directory not found: $var_dir"
	must run_as "$DEPLOY" 'mkdir -p --' "$1"
	must mkdir -m 700 -- "$2"
}

_backup_import_publish() { # STAGE DEST
	local stage=$1 dest=$2
	must flock -x 9
	[[ ! -e $dest && ! -L $dest ]] || die "Backup already exists: $dest"
	must chown "$DEPLOY:$DEPLOY" -- "$stage"
	must mv -T -- "$stage" "$dest"
} 9<"${2%/*}"

backup_import() { # DEPLOY= MACHINE= BACKUP_MACHINE TIMESTAMP
	local backup_machine=$1 timestamp=$2
	check_backup_timestamp "$timestamp"
	checkvars DEPLOY MACHINE
	check_machine "$backup_machine"
	md_var app_subdir .
	deploy_backups_dir "$R1"; local backups_dir=$R1
	local src_dir=/home/mm_backup/$DEPLOY/$timestamp
	local dest=$backups_dir/$timestamp
	if [[ $DRY ]]; then
		say "DRY: import $backup_machine:$src_dir to $MACHINE:$dest"
		return
	fi

	local stage
	stage=$(mktemp -d) || die "Cannot make a temporary backup directory"
	on_exit rm -rf -- "$stage"
	local files=$stage/files
	must mkdir -- "$files"
	SRC_MACHINE=$backup_machine SRC_DIR=$src_dir/./. DST_DIR=$files NODELETE=1 rsync_dir

	[[ -d $files/uploads && ! -L $files/uploads ]] || die "Backup uploads missing"
	local db=$files/db.mdbx
	if [[ ! -f $db ]]; then
		db=$files/db.delta
		[[ -f $files/db.base.mdbx && ! -L $files/db.base.mdbx ]] \
			|| die "Incremental backup base database missing"
	fi
	[[ -f $db && ! -L $db ]] || die "Backup database missing"

	local header
	if IFS= read -r -N 21 header < "$db" && [[ $header == age-encryption.org/v1 ]]; then
		local key=var/.backup_decrypt_key file
		[[ -r $key ]] || die "Backup decryption key missing: $key"
		must find "$files" -type f -print0 > "$stage/files-list"
		while IFS= read -r -d '' file; do
			must age -d -i "$key" -o "$stage/decrypted" -- "$file"
			must mv -T -- "$stage/decrypted" "$file"
		done < "$stage/files-list"
	fi

	if [[ $db == "$files/db.delta" ]]; then
		local base_file=$files/base
		[[ -f $base_file && ! -L $base_file ]] || die "Incremental backup base missing"
		local base=$(<"$base_file")
		is_backup_timestamp "$base" || die "Invalid incremental backup base: $base"
	fi

	local dst_stage=$dest~import-${stage##*.}
	FUNCS=_backup_import_mkdir must ssh_script _backup_import_mkdir "$backups_dir" "$dst_stage"
	on_exit ssh_script 'rm -rf --' "$dst_stage"
	DST_MACHINE=$MACHINE SRC_DIR=$stage/./files DST_DIR=$dst_stage/ \
		DST_USER=$DEPLOY NODELETE=1 rsync_dir
	FUNCS=_backup_import_publish must ssh_script _backup_import_publish "$dst_stage" "$dest"
	trap - EXIT
	must rm -rf -- "$stage"
}

backup_restore() { # DEPLOY= MACHINE= TIMESTAMP [BACKUP_MACHINE]
	local timestamp=$1 backup_machine=$2
	[[ $backup_machine ]] && check_machine "$backup_machine"
	check_backup_timestamp "$timestamp"

	must dry md_ssh_script app backup full
	if [[ $backup_machine ]]; then
		must backup_import "$backup_machine" "$timestamp"
	fi
	must dry md_ssh_script deploy_restore_app "$timestamp"
}
