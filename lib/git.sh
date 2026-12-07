# git lib: git wrappers...

# make repeated git pulls faster by reusing SSH connections.
export GIT_SSH_COMMAND="ssh -o ConnectTimeout=3 -o ControlMaster=auto -o ControlPath=~/.ssh/control-%h-%p-%r -o ControlPersist=600"

install_git() {
	package_install git
	say; say "Configuring git for pushing..."
	git_config_default_branch master
	git_config_user "mm@allegory.ro" "Many Machines"
	git_keys_update
	git_install_git_up
}

git_config_default_branch() {
	checknosp "$1"
	git config --global init.defaultBranch $1
}

git_install_git_up() {
	say "Installing 'git up' command..."
	local git_up=/usr/lib/git-core/git-up
	local s='
msg="$1"; [ "$msg" ] || msg="unimportant"
git add -A .
git commit -m "$msg"
git push
'
	must save "$s" $git_up
	must chmod +x $git_up

	# sneak that in here...
	git config --global alias.st status
}

git_config_user() { # email name
	must git config --global user.email "$1"
	must git config --global user.name "$2"
}

is_git_commit_hash() {
	[[ $1 =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]]
}

_git_checkout_commit() { # COMMIT [QUIET]
	local commit=$1 quiet=$2
	if [[ $(git rev-parse --verify --quiet "$commit^{commit}") != "$commit" ]]; then
		must git fetch --depth=1 $quiet origin "$commit"
	fi
	must git checkout $quiet --detach "$commit"
}

git_clone_for() { # USER REPO DIR [VERSION [SDK_SUBDIR SDK_COMMIT]]
	local USER=$1 REPO=$2 DIR=$3 VERSION=${4:-master}
	local sdk_subdir=$5 sdk_commit=$6
	checkvars USER REPO DIR
	local is_commit=
	is_git_commit_hash "$VERSION" && is_commit=1
	say "Pulling $DIR $VERSION from $REPO ..."
	(
	local QUIET; [[ $DEBUG ]] || QUIET=-q
	must mkdir -p $DIR
	must chown -Rh root:root $DIR
	must cd $DIR
	if [[ -d .git ]]; then
		local changes
		if [[ $sdk_commit ]]; then
			changes=$(git status --porcelain -- . ":(exclude,literal)$sdk_subdir") \
				|| die "Cannot check local changes in $DIR"
			changes+=$(git diff --cached --name-only -- "$sdk_subdir") \
				|| die "Cannot check staged changes in $DIR/$sdk_subdir"
		else
			changes=$(git status --porcelain 2>/dev/null)
		fi
		if [[ $changes && ! $FORCE_CHECKOUT ]]; then
			[[ $is_commit ]] && die "$DIR has local changes. Cannot check out $VERSION."
			say
			say "${LIGHTRED}Skipping $DIR: has local changes (set FORCE_CHECKOUT=1 to overwrite)${ENDCOLOR}"
			say
			exit 0
		fi
		[[ $changes && $FORCE_CHECKOUT ]] && must git reset --hard
	else
		must git init $QUIET
	fi
	if [[ $sdk_commit && -e $sdk_subdir/.git ]]; then
		local sdk_changes
		sdk_changes=$(git -C "$sdk_subdir" status --porcelain) \
			|| die "Cannot check local changes in $DIR/$sdk_subdir"
		if [[ $sdk_changes ]]; then
			[[ $FORCE_CHECKOUT ]] || die "$DIR/$sdk_subdir has local changes."
			must git -C "$sdk_subdir" reset --hard
		fi
	fi
	run  git remote rm  origin 2>/dev/null
	must git remote add origin $REPO
	if [[ $is_commit ]]; then
		_git_checkout_commit "$VERSION" "$QUIET"
	else
		must git -c advice.objectNameWarning=false fetch --depth=1 $QUIET origin "$VERSION:refs/remotes/origin/$VERSION"
		must git -c advice.detachedHead=false checkout $QUIET -B "$VERSION" "origin/$VERSION"
	fi
	local commit; commit=$(git rev-parse --short HEAD) || die "git rev-parse --short HEAD [$?]"
	say "Done. Now at: $commit"
	if [[ $sdk_commit ]]; then
		must innermost_subpath_with_file .gitmodules "$PWD/$sdk_subdir"
		(
		must cd "$R1"
		if [[ ! -e $R2/.git ]]; then
			must git submodule update $QUIET --init -- "$R2"
		fi
		must cd "$R2"
		_git_checkout_commit "$sdk_commit" "$QUIET"
		) || exit
	elif [[ $SUBMODULES ]]; then
		local SUB_PATH
		for SUB_PATH in $SUBMODULES; do
			must innermost_subpath_with_file .gitmodules $PWD/$SUB_PATH
			(
			say "Pulling $R1/$R2 ..."
			must cd $R1
			must git submodule update $QUIET --init --remote $R2
			local commit; commit=$(cd $R2 && git rev-parse --short HEAD) || die "git rev-parse --short HEAD [$?]"
			say "Done. Now at: $commit"
			) || exit
		done
	fi
	exit 0
	)
	local ret=$?
	must chown -Rh $USER:$USER $DIR
	[[ $ret != 0 ]] && exit $ret
}

install_mgit() {
	git_clone_for root git@github.com:capr/multigit.git /opt/mgit
	must ln -sf /opt/mgit/mgit /usr/local/bin/mgit
}

_git_keys_update_for_user() { # USER
	local USER="$1"
	checkvars USER GIT_HOSTS-
	for NAME in $GIT_HOSTS; do
		say "Updating git key '$NAME' for user '$USER' ..."
		local -n HOST=GIT_${NAME^^}_HOST
		local -n SSH_KEY=GIT_${NAME^^}_SSH_KEY
		local -n SSH_HOSTKEY=GIT_${NAME^^}_SSH_HOSTKEY
		checkvars HOST SSH_KEY- SSH_HOSTKEY-
		ssh_host_config_update_for_user $USER $HOST mm_$NAME "$SSH_KEY" "$SSH_HOSTKEY" unstable_ip
	done
}
git_keys_update() { # [USERS]
	local USERS=$1
	[[ $USERS ]] || { machine_deploys; USERS="root $R1"; }
	for USER in $USERS; do
		_git_keys_update_for_user $USER
	done
}
