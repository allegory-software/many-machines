# backup lib:
# - rsync-based backups to own vps machines.
# - restic-based backups for backblaze.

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
	# Accept rsync pushes into new timestamp dirs. Delete backups older than the
	# minimum retention age while over quota, link unchanged files to the latest
	# backup, and publish with an atomic rename.
	save '#!/bin/bash
'"$(declare -f is_backup_timestamp)"'
quota_kb='$(( BACKUP_QUOTA_GB * 1024 * 1024 ))'
cd /home/mm_backup/$1 || exit 1
read -r command server args <<< "$SSH_ORIGINAL_COMMAND"
read -r flags dot dir more <<< "$args"
ts=${dir%/}
[[ $command == rsync && $server == --server && $dot == . && ! $more \
	&& $flags =~ ^-[rltz]+e\.[a-zA-Z]+$ ]] && is_backup_timestamp "$ts" || exit 1

if [[ -e $ts ]]; then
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

# runs as the deploy user: set up the key and ssh files in the app's var dir.
_backup_key_setup() { # "HOSTS_CONFIG" "KNOWN_HOSTS" [rotate]
	local hosts_config=$1 known_hosts=$2 rotate=$3
	local dir=/home/$DEPLOY/app/$APP_SUBDIR/var/mm_backup # backup ssh files dir
	[[ $rotate == rotate ]] && rm_dir $dir
	[[ -d $dir ]] || must mkdir -m 700 $dir
	if [[ ! -e $dir/key ]]; then
		must ssh-keygen -q -t ed25519 -N '' -C $DEPLOY -f $dir/key
		rm_file $dir/key.pub
	fi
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
	must ssh-keygen -y -f $dir/key
}

# set up the backup key for a deploy, authorize it on the deploy's backup
# machines and remove the keys of deploys that don't back up there anymore.
backup_key_setup() { # DEPLOY= MACHINE= [rotate]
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
	pubkey=$(AS_DEPLOY=1 md_ssh_script _backup_key_setup \
		"$hosts_config" "$known_hosts" "$1") || die "_backup_key_setup [$?]"
	for backup_machine in $backup_machines; do
		MACHINE=$backup_machine backup_keys_update "$DEPLOY" "$pubkey"
	done
}

backup_key_gen() { # DEPLOY= MACHINE=
	backup_key_setup rotate
}

deploy_install_backup() {
	if [[ $BACKUP_MACHINES ]]; then
		must run_as "$DEPLOY" 'mkdir -p --' /home/$DEPLOY/app/$APP_SUBDIR/var
	fi
}

deploy_postinstall_backup() {
	if md_var backup_machines && [[ $R1 ]]; then
		backup_key_setup
	fi
	md_var backup_restic_repos
	local repo
	for repo in $R1; do
		backup_restic $repo cat config > /dev/null 2>&1 || must backup_restic $repo init
	done
}

# restic repos ----------------------------------------------------------------

is_backup_restic_repo() { # DEPLOY= NAME
	md_var backup_restic_repos
	[[ " $R1 " == *" $1 "* ]]
}

# emit the app conf lines with the settings of each restic repo.
backup_restic_conf() { # BACKUP_RESTIC_REPOS= BACKUP_RESTIC_<REPO>_<KEY>=...
	local repo key var
	for repo in $BACKUP_RESTIC_REPOS; do
		for key in repo key_id key password; do
			var=BACKUP_RESTIC_${repo^^}_${key^^}
			printf "%s\n" "backup_restic_${repo}_$key = '${!var}'"
		done
	done
}

backup_restic() { # DEPLOY= REPO RESTIC_ARGS...
	local repo=$1; shift
	must md_var backup_restic_${repo}_repo;      local url=$R1
	must md_var backup_restic_${repo}_rw_key_id; local key_id=$R1
	must md_var backup_restic_${repo}_rw_key;    local key=$R1
	must md_var backup_restic_${repo}_password;  local password=$R1
	RESTIC_REPOSITORY=$url/$DEPLOY RESTIC_PASSWORD=$password \
		AWS_ACCESS_KEY_ID=$key_id AWS_SECRET_ACCESS_KEY=$key restic "$@"
}

backup_restic_prune() { # DEPLOY= DAYS
	local days=$1
	checkvars days
	md_var backup_restic_repos
	local repo
	for repo in $R1; do
		# each backup has its own path, so restic's default grouping by path
		# would make every snapshot the newest of its group and keep them all.
		must backup_restic $repo forget --group-by '' --keep-within ${days}d --prune
	done
}

# backup list -----------------------------------------------------------------

backup_list() { # DEPLOY= MACHINE= [BACKUP_MACHINE|RESTIC_REPO]
	local backup_machine=$1
	checkvars DEPLOY MACHINE
	if [[ ! $backup_machine ]]; then
		must md_ssh_script app backup-ls
	elif is_backup_restic_repo "$backup_machine"; then
		must backup_restic $backup_machine snapshots
	else
		check_machine "$backup_machine"
		MACHINE=$backup_machine must ssh_script '
			for name in $(ls -- /home/mm_backup/$DEPLOY); do
				is_backup_timestamp "$name" || continue
				printf "%s\n" "$name"
			done'
	fi
}

# backup import ---------------------------------------------------------------

backup_import() { # DEPLOY= MACHINE= TIMESTAMP BACKUP_MACHINE|RESTIC_REPO
	local timestamp=$1 backup_machine=$2
	check_backup_timestamp "$timestamp"
	checkvars DEPLOY MACHINE
	local is_restic= # import from a restic repo instead of a backup machine
	is_backup_restic_repo "$backup_machine" && is_restic=1
	[[ $is_restic ]] || check_machine "$backup_machine"
	md_var app_subdir .
	deploy_backups_dir "$R1"; local backups_dir=$R1
	local src_dir=/home/mm_backup/$DEPLOY/$timestamp
	local dest=$backups_dir/$timestamp
	if [[ $DRY ]]; then
		say "DRY: import $backup_machine:$src_dir to $MACHINE:$dest"
		return
	fi

	if VARS="dest $VARS" ssh_script '[[ -d $dest && ! -L $dest ]]'; then
		say "Using already imported backup: $dest"
		return
	elif [[ $? != 1 ]]; then
		die "Cannot check imported backup: $dest"
	fi

	local stage
	stage=$(mktemp -d) || die "Cannot make a temporary backup directory"
	on_exit rm -rf -- "$stage"
	local files=$stage/files
	must mkdir -- "$files"
	if [[ $is_restic ]]; then
		must backup_restic $backup_machine restore latest --tag $timestamp --target $files
	else
		SRC_MACHINE=$backup_machine SRC_DIR=$src_dir/./. DST_DIR=$files NODELETE=1 rsync_dir
	fi

	local db_file=$files/db.mdbx header
	[[ -f $db_file.zst ]] && db_file+=.zst
	if IFS= read -r -N 21 header < "$db_file" && [[ $header == age-encryption.org/v1 ]]; then
		local key=var/.backup_decrypt_key file dst_file
		[[ -r $key ]] || die "Backup decryption key missing: $key"
		must find "$files" -type f -print0 > "$stage/files-list"
		while IFS= read -r -d '' file; do
			dst_file=$file
			if [[ $file == "$files/db.mdbx.zst" || $file == "$files/db.delta.zst" ]]; then
				age -d -i "$key" -- "$file" | zstd -qd -c > "$stage/decrypted" \
					|| die "Cannot decrypt and decompress backup file: $file"
				dst_file=${file%.zst}
			else
				must age -d -i "$key" -o "$stage/decrypted" -- "$file"
			fi
			# the encrypted file has the original's mtime, which rsync needs for
			# linking unchanged files to an existing backup.
			must touch -r "$file" -- "$stage/decrypted"
			must mv -T -- "$stage/decrypted" "$dst_file"
			[[ $dst_file == "$file" ]] || must rm -- "$file"
		done < "$stage/files-list"
	fi

	# link unchanged files to the closest newer backup. In backup_restore, that is
	# the full backup made just before the import.
	local newer
	newer=$(VARS="backups_dir timestamp $VARS" ssh_script '
		for name in $(ls -- "$backups_dir"); do
			is_backup_timestamp "$name" && [[ $name > $timestamp ]] || continue
			printf "%s\n" "$name"
			break
		done') || die "Cannot list backups: $backups_dir"

	local dst_stage=$dest~import
	AS_DEPLOY=1 must ssh_script 'mkdir -p -m 700 --' "$dst_stage"
	DST_MACHINE=$MACHINE SRC_DIR=$stage/./files DST_DIR=$dst_stage/ \
		LINK_DIR=${newer:+../$newer} DST_USER=$DEPLOY NODELETE=1 NOPERMS=1 rsync_dir
	AS_DEPLOY=1 must ssh_script 'mv -T --' "$dst_stage" "$dest"
}

backup_restore() { # DEPLOY= MACHINE= TIMESTAMP [BACKUP_MACHINE|RESTIC_REPO]
	local timestamp=$1 backup_machine=$2
	if [[ $backup_machine ]] && ! is_backup_restic_repo "$backup_machine"; then
		check_machine "$backup_machine"
	fi
	check_backup_timestamp "$timestamp"

	must dry md_ssh_script app backup full
	if [[ $backup_machine ]]; then
		must backup_import "$timestamp" "$backup_machine"
	fi
	must dry md_ssh_script deploy_restore_app "$timestamp"
}
