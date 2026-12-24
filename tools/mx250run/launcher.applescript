on go(f)
	set p to POSIX path of f
	set r to (POSIX path of (path to home folder)) & "Applications/MX250/mx250run"
	do shell script "nohup " & quoted form of r & " " & quoted form of p & " > /tmp/mx250run.log 2>&1 &"
end go
on run
	go(choose file with prompt "选一个游戏或 App，用 MX250 运行" of type {"com.apple.application-bundle"} default location (path to applications folder))
end run
on open fs
	repeat with f in fs
		go(f)
	end repeat
end open
