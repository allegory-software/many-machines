# ssh lib: ssh config and operation wrappers.

# common ssh options for ssh, autossh, sshfs and rsync
ssh_opt() { # MACHINE= [SSH_CLOSE=] [interactive|script] [PORT] -> SSH options, command prefix
	local mode=$1 port=$2 password_file
	DEPLOY= md_varfile root_pass && password_file=$R1
	R2=()
	R1=(
		-o ConnectTimeout=3
		-o PreferredAuthentications=publickey${password_file:+,password}
		-o UserKnownHostsFile=$PWD/var/machines/$MACHINE/.ssh_hostkey
		-o HostKeyAlias=$MACHINE
	)
	[[ $port ]] && R1+=(-o "Port=$port")
	if [[ $password_file ]]; then
		R2=(env
			SSH_ASKPASS="$PWD/lib/ssh-askpass"
			SSH_ASKPASS_REQUIRE=force
			MM_SSH_ROOT_PASS_FILE="$PWD/$password_file"
		)
		R1+=(
			-o BatchMode=no
			-o PasswordAuthentication=yes
			-o StrictHostKeyChecking=yes
			-o NumberOfPasswordPrompts=1
		)
		[[ $mode ]] && R1+=(-l root)
	elif [[ $mode == script ]]; then
		R1+=(-o BatchMode=yes)
	fi
	# try current key but also any old keys, in case the pubkey was not updated
	# on the remote host when the privkey was renewed.
	set +f # enable globbing
	local a=($HOME/.ssh/id_rsa.~* $HOME/.ssh/id_rsa $HOME/.ssh/id_ed25519.~* $HOME/.ssh/id_ed25519)
	set -f
	local i n=${#a[@]}
	for ((i=n-1; i>=0; i--)); do
		[[ -f ${a[$i]} ]] && R1+=(-o "IdentityFile=${a[$i]}")
	done
	[[ $SSH_CLOSE ]] || R1+=(
		-o ControlMaster=auto
		-o ControlPath="$HOME/.ssh/control-$MACHINE-%h-%p-%r"
		-o ControlPersist=600
	)
}

ssh_to() { # [AS_USER=] [AS_DEPLOY=1 DEPLOY=] MACHINE= [SSH_TTY=1] ["SCRIPT" ARGS...] [< STDIN]
	local LOCAL_PORT=${LOCAL_PORT:-$REMOTE_PORT}
	[[ $AS_DEPLOY && $DEPLOY ]] && local AS_USER=$DEPLOY
	[[ $1 ]] || local MM_SSH_TTY=1
	local sudo; [[ $AS_USER ]] && { [[ $1 ]] && sudo="sudo -i -u $AS_USER --" || sudo="su - $AS_USER --"; }
	this_machine
	if [[ $MACHINE == $R1 ]]; then
		# mm runs as root; run the string that ssh passes to the remote shell.
		local cmd="$sudo $*"; [[ $cmd == " " ]] && cmd="exec bash -l"
		LC_ALL=C.UTF-8 run bash -c "cd /root && $cmd"; local ret=$?
	else
		ip_port_of "$MACHINE" ssh; local HOST=$R1 PORT=$R2
		local mode=script; [[ $MM_SSH_TTY ]] && mode=interactive
		ssh_opt "$mode" "$PORT"
		R1+=(-o SendEnv=LC_ALL)
		[[ $MM_SSH_TTY ]] && R1+=(-t)
		# NOTE: ssh relays the remote command's exit code back to the user,
		# so it's hard to tell when ssh fails from when the command fails,
		# so all scripts must exit with code 0, anything else will cause an abort.
		LC_ALL=C.UTF-8 run "${R2[@]}" ssh "${R1[@]}" "$HOST" -- $sudo "$@"; local ret=$?
	fi
	[[ $ret == 0 ]] || debug "MACHINE=$MACHINE ssh_to $sudo: [$ret]"
	return $ret
}

# NOTE: no stdin support with ssh_script because we feed the script that includes
# all the libs and many vars via stdin because it wouldn't fit in an arg.
ssh_script() { # [AS_USER=] [AS_DEPLOY=1 DEPLOY=] [MM_LIBS="lib1 ..."] MACHINE= [FUNCS="fn1 ..."] [VARS="VAR1 ..."] [MD_VARS=1] ["SCRIPT" ARGS...]
	local SCRIPT=$1; shift
	checkvars MACHINE SCRIPT-
	quote_args "$@"; local ARGS="${R1[*]}"
	[[ $FUNCS ]] && local FUNCS=$(declare -f $FUNCS)
	local VARNAMES="DEBUG VERBOSE DRY FORCE_CHECKOUT MACHINE DEPLOY MM_LIBS $VARS"
	local VARS=$(declare -p $VARNAMES 2>/dev/null)
	[[ $MD_VARS ]] && { NO_PRIVATE_VARS=1 md_vars; VARS+=$'\n'"${R1[*]}"; }
	debug "-------------------------------------------------------"
	debug "ssh_to ARGS   : $ARGS"
	debug "ssh_to SCRIPT :"
	debug "-------------------------------------------------------"
	debug "$VARS"
	debug "$SCRIPT"
	debug "-------------------------------------------------------"
	if [[ $MM_DEBUG_LIB ]]; then
		# rsync lib to machine and load from there:
		# slower (takes ~1s) but reports line numbers correctly on errors.
		local DST_DIR=/root/.mm
		local DST_USER=root
		[[ $AS_USER ]] && {
			DST_DIR=/home/$AS_USER/.mm
			DST_USER=$AS_USER
		}
		QUIET=1 SRC_DIR=lib    DST_MACHINE=$MACHINE rsync_dir
		QUIET=1 SRC_DIR=libopt DST_MACHINE=$MACHINE rsync_dir
		run ssh_to bash -s <<< "
$VARS
$FUNCS
. ~/.mm/lib/all
cd ~/.mm || exit 1
$SCRIPT $ARGS
"
	else
		# include lib contents in the script:
		# faster but doesn't report line numbers correctly on errors in lib code.
		run ssh_to bash -s <<< "
$VARS
set -f # disable globbing
shopt -s nullglob
set -o pipefail
mkdir -p ~/.mm
cd ~/.mm || exit 1
$(for LIB in ${MM_STD_LIBS[@]}; do cat $LIB; done)
$(for LIB in $MM_LIBS; do cat libopt/$LIB.sh; done)
$FUNCS
$SCRIPT $ARGS
"
	fi
}

md_ssh_script() {
	MD_VARS=1 ssh_script "$@"
}

# TODO: make this safe with temp file!
# TODO: USER & MODE
ssh_save_stdin() { # FILE [USER] [MODE]
	local file=$1
	checkvars file
	sayn "Saving stdin to remote file: '$file' ... " # TODO: ${user:+ user=$user}${mode:+ mode=$mode} ... "
	dry ssh_to "mkdir -p \`dirname $file\` && cat > $file"
	say OK
}

ssh_save() { # S FILE [USER] [MODE]
	local s=$1 file=$2; shift; shift
	checkvars file
	ssh_save_stdin $file "$@" <<< "$s"
}

# ssh config -----------------------------------------------------------------

ssh_hostkey() {
	machine_of "$1"; local MACHINE=$R1
	catfile var/machines/$MACHINE/.ssh_hostkey
}

ssh_hostkey_update() {
	ip_port_of "$MACHINE" ssh; local IP=$R1 PORT=$R2 MACHINE=$R3
	say "Updating SSH host fingerprint for machine: $MACHINE ..."
	local hostkey line
	hostkey=$(must ssh-keyscan -4 -T 2 -t ed25519 -p "${PORT:-22}" "$IP") || exit 1
	# newer ssh-keyscan also saves a "# HOST:PORT SSH-2.0-..." line: skip it.
	while IFS= read -r line; do
		[[ $line == \#* ]] && continue
		hostkey="$MACHINE ${line#* }"
	done <<< "$hostkey"
	local file=var/machines/$MACHINE/.ssh_hostkey
	printf '%s\n' "$hostkey" > "$file" || die "Cannot write $file."
}

ssh_mk_config_dir() {
	must mkdir -p $HOME/.ssh
	must chown $USER:$USER $HOME/.ssh
	must chmod 700 $HOME/.ssh
}

ssh_host_config_update_for_user() { # USER HOST KEYNAME KEY HOSTKEY [unstable_ip]
	local USER=$1 HOST=$2 KEYNAME=$3 KEY=$4 HOSTKEY=$5 UNSTABLE_IP=$6
	local HOME=/home/$USER; [ $USER == root ] && HOME=/root
	checkvars USER HOST KEYNAME KEY- HOSTKEY-
	say "Configuring SSH key '$KEYNAME' for host '$HOST' for user '$USER' ..."

	ssh_mk_config_dir

	local KEYFILE=$HOME/.ssh/${KEYNAME}.key
	save "$KEY"$'\n' $KEYFILE $USER 600 # \n is important!

	local HOSTKEYFILE=$HOME/.ssh/${KEYNAME}.hostkey
	save "$HOSTKEY" $HOSTKEYFILE $USER 600

	local CONFIG=$HOME/.ssh/config
	touch "$CONFIG"
	local s=$(sed 's/^Host/\n&/' $CONFIG | sed '/^Host '"$HOST"'$/,/^$/d;/^$/d')
	s="$s
Host $HOST
  HostName $HOST
  IdentityFile $KEYFILE
  UserKnownHostsFile $HOSTKEYFILE "
	[ "$UNSTABLE_IP" ] && s+="
  CheckHostIP no"
	save "$s" $CONFIG $USER 600
}

ssh_pubkey() { # [USER=]
	local USER=${1:-$USER}
	checkvars USER
	local HOME; [[ $USER == root ]] && HOME=/root || HOME=/home/$USER
	first_file \
		$HOME/.ssh/id_ed25519 \
		$HOME/.ssh/id_rsa \
		|| return 1
	R1=`must ssh-keygen -y -f $R1` || exit 1
}

_ssh_pubkeys() { # [USERS]
	local USERS=$1
	[[ $USERS ]] || USERS=`echo root; ls -1 /home`
	for USER in $USERS; do
		local HOME=/home/$USER; [[ $USER == root ]] && HOME=/root
		local kf=$HOME/.ssh/authorized_keys
		[[ -f $kf ]] || continue
		awk -v machine="$MACHINE" -v user="$USER" '
			BEGIN { key_type = "^(ssh|ecdsa|sk)-" }
			$1 ~ /^#/ { next }
			# remove options: comma-separated, quoted values may hold blanks.
			$1 !~ key_type {
				sub(/^[[:blank:]]*([^[:blank:]"]|"([^"\\]|\\.)*")*[[:blank:]]+/, "")
			}
			$1 ~ key_type && NF >= 2 { print machine, user, $0 }
		' $kf
	done
}
ssh_pubkeys() { # [USERS]
	local USERS=$1
	local FMT="%-10s %-10s %-12s %-22s %-10s %-10s\n"
	printf "$WHITE$FMT$ENDCOLOR" MACHINE USER TYPE KEY KEYNAME DEVICE
	local -A map
	local device; for device in `ls var/machines`; do
		catfile var/machines/$device/ssh_pubkey || continue
		read -r type key name <<< "$R1"
		map["$type $key"]=$device
	done
	ssh_pubkey; local MY_PUBKEY=$R1
	local machine user type key name
	QUIET=1 each_machine ssh_script "_ssh_pubkeys" "$USERS" \
		| while read -r machine user type key name; do
			local device=${map["$type $key"]}
			printf "$FMT" $machine $user $type ${key: -20} "$name" ${device:-?}
		done
}

_ssh_pubkey_add() {
	if [[ -f $AK_FILE ]]; then
		remove_line "$PUBKEY" $AK_FILE
		append "$PUBKEY"$'\n' $AK_FILE
	else
		ssh_mk_config_dir
		save "$PUBKEY"$'\n' $AK_FILE
	fi
}
_ssh_pubkey_remove() {
	remove_line "$PUBKEY" $AK_FILE
}
_ssh_pubkey_do() { # fn "PUBKEY" [USERS]
	local fn=$1 PUBKEY=$2 USERS=$3
	checkvars PUBKEY-
	[[ $USERS ]] || { machine_deploys; USERS="root $R1"; }
	for USER in $USERS; do
		local HOME=/home/$USER; [[ $USER == root ]] && HOME=/root
		local AK_FILE=$HOME/.ssh/authorized_keys
		$fn
	done
}
ssh_pubkey_add()    { _ssh_pubkey_do _ssh_pubkey_add    "$@"; }
ssh_pubkey_remove() { _ssh_pubkey_do _ssh_pubkey_remove "$@"; }

# rsync ----------------------------------------------------------------------

# SRC_DIR= [FILE_LIST_FILE=] [FILE_LIST=] [DST_DIR=] [SRC_MACHINE=] [DST_MACHINE=] \
#   [MOVE=1] [NODELETE=1] [NOPERMS=1] [LINK_DIR=] [DST_USER=] [DST_GROUP=] \
#   [PROGRESS=1] [DRY=1] [VERBOSE=1] rsync_dir
rsync_dir() {
	local SRC=$SRC_DIR
	local DST=${DST_DIR:-$SRC_DIR}
	local PROGRESS=$PROGRESS; [[ $TERM ]] || PROGRESS=
	checkvars SRC DST LINK_DIR?

	[[ $SRC_MACHINE && $DST_MACHINE ]] && die "Can't copy between two remotes."
	local MACHINE=$SRC_MACHINE$DST_MACHINE port
	if [[ $MACHINE ]]; then
		ip_port_of "$MACHINE" ssh; port=$R2
		[[ $SRC_MACHINE ]] && SRC="root@$R1:$SRC"
		[[ $DST_MACHINE ]] && DST="root@$R1:$DST"
	fi

	sayn "Sync'ing${DRY:+ DRY}: '${SRC_MACHINE:+$SRC_MACHINE:}$SRC_DIR' -> '${DST_MACHINE:+$DST_MACHINE:}$DST_DIR'${LINK_DIR:+ lnk '$LINK_DIR'} ... "
	[[ $DRY ]] && local VERBOSE=1
	[[ $PROGRESS ]] && say

	local -a ssh_cmd R2=()
	if [[ $MACHINE ]]; then
		ssh_opt "" "$port"
		ssh_cmd=(ssh "${R1[@]}")
	fi

	[[ $LINK_DIR && ! $DST_MACHINE ]] && {
		LINK_DIR=`realpath $LINK_DIR`
		[[ -d $LINK_DIR ]] || die "rsync: LINK_DIR '$LINK_DIR' does not exist"
	}

	# NOTE: use `foo/bar/./baz/qux` dot syntax to end up with `$DST_DIR/baz/qux` !
	R1=("${R2[@]}" rsync
		--recursive --relative --links --times --devices --specials --hard-links --timeout=5
		--ignore-missing-args
		${PROGRESS:+--info=progress2}
		${LINK_DIR:+--link-dest="$LINK_DIR"}
		${MOVE:+--remove-source-files}
		${DST_USER:+--chown=$DST_USER:${DST_GROUP:-$DST_USER}}
		${FILE_LIST_FILE+--files-from="$FILE_LIST_FILE"}
		${DRY:+--dry-run}
		${VERBOSE:+-v}
	)
	[[ $FILE_LIST ]] && R1+=()
	[[ $NOPERMS ]] || R1+=(--perms)
	[[ $NODELETE ]] || R1+=(--delete)
	[[ $ssh_cmd ]] && R1+=(-e "${ssh_cmd[*]}")
	if [[ $FILE_LIST ]]; then
		sayn "(with FILE_LIST) ... "
		must "${R1[@]}" --files-from=<(printf "%s\n" "$FILE_LIST") "$SRC" "$DST"
	else
		must "${R1[@]}" "$SRC" "$DST"
	fi
	[[ $PROGRESS ]] || say OK
}

rsync_upload() { # SRC_DIR DST_DIR
	checkvars MACHINE
	DST_MACHINE=$MACHINE SRC_DIR=$1 DST_DIR=$2 rsync_dir
}

rsync_download() { # SRC_DIR DST_DIR
	checkvars MACHINE
	SRC_MACHINE=$MACHINE SRC_DIR=$1 DST_DIR=$2 rsync_dir
}
