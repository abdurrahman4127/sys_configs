function opencode --wraps=opencode
    # Ensure the FreeLLMAPI router is up before OpenCode starts.
    if not curl -sf -m 1 http://127.0.0.1:31415/api/ping >/dev/null
        nohup /home/ar/.local/bin/freellmapi-launch.sh >/dev/null 2>&1 &
        for i in (seq 1 20)
            curl -sf -m 1 http://127.0.0.1:31415/api/ping >/dev/null; and break
            sleep 0.5
        end
    end
    command opencode $argv
end
