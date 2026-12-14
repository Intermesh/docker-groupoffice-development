<?php
/**
 * git-guard: PreToolUse hook for the Bash tool of a kbot session. Installed as
 * /usr/local/share/kbot/git-guard.php by kbot/Dockerfile and registered in
 * managed-settings.json.
 *
 * Denies git push, git remote and git config, and the global options that set
 * configuration or run other programs (-c, --config-env, --exec-path).
 *
 * Permission rules can't do this: their * also matches spaces, so a rule like
 * "Bash(git * config*)" denied `git -C <path> commit -m "... not configured"`
 * as well, and a commit was lost (#38474). This hook splits the command into
 * words, so text inside quotes such as a commit message is one word, and it
 * finds the real git subcommand after the global options.
 *
 * Reads the hook input (JSON) on stdin. Exits 0 to let the permission rules
 * decide, or 2 with the reason on stderr to deny. It never allows anything
 * itself, and it denies when it can't parse the command or fails.
 */

const DENIED_SUBCOMMANDS = ['push', 'remote', 'config'];

/** Global git options that take the next word as their value */
const GIT_OPTIONS_WITH_VALUE = ['-C', '--git-dir', '--work-tree', '--namespace', '--super-prefix', '--attr-source'];

/**
 * Check a shell command for denied git calls.
 *
 * @return string|null The reason to deny, or null when no denied git call was found
 */
function checkCommand(string $command, int $depth = 0): ?string
{
	if ($depth > 10) {
		return "the command is nested too deeply to check";
	}

	$words = [];       // words of the current simple command
	$word = null;      // current word, null when between words
	$len = strlen($command);

	$endWord = function () use (&$words, &$word) {
		if ($word !== null) {
			$words[] = $word;
			$word = null;
		}
	};
	$endCommand = function () use (&$words, $endWord): ?string {
		$endWord();
		$reason = checkWords($words);
		$words = [];
		return $reason;
	};

	for ($i = 0; $i < $len; $i++) {
		$c = $command[$i];

		if ($c === '\\') {
			// An escaped newline continues the line; otherwise the next character is literal
			if ($i + 1 < $len && $command[$i + 1] !== "\n") {
				$word = ($word ?? '') . $command[$i + 1];
			}
			$i++;
			continue;
		}

		if ($c === "'") {
			$end = strpos($command, "'", $i + 1);
			if ($end === false) {
				return "it has an unclosed single quote";
			}
			$word = ($word ?? '') . substr($command, $i + 1, $end - $i - 1);
			$i = $end;
			continue;
		}

		if ($c === '"') {
			$text = '';
			for ($i++; $i < $len && $command[$i] !== '"'; $i++) {
				if ($command[$i] === '\\' && $i + 1 < $len && strpos('"\\$`', $command[$i + 1]) !== false) {
					$i++;
				}
				$text .= $command[$i];
			}
			if ($i >= $len) {
				return "it has an unclosed double quote";
			}
			// Command substitution runs inside double quotes too: check the text as a command
			if (str_contains($text, '$(') || str_contains($text, '`')) {
				$reason = checkCommand($text, $depth + 1);
				if ($reason !== null) {
					return $reason;
				}
			}
			$word = ($word ?? '') . $text;
			continue;
		}

		if ($c === '$' && $i + 1 < $len && $command[$i + 1] === '(') {
			// $( starts a new command
			if (($reason = $endCommand()) !== null) {
				return $reason;
			}
			$i++;
			continue;
		}

		if (strpos(";&|()`\n", $c) !== false) {
			if (($reason = $endCommand()) !== null) {
				return $reason;
			}
			continue;
		}

		if ($c === ' ' || $c === "\t" || $c === '<' || $c === '>') {
			$endWord();
			continue;
		}

		$word = ($word ?? '') . $c;
	}

	return $endCommand();
}

/**
 * Check the words of one simple command. Every word named git counts as a git
 * call, also after a prefix such as env, xargs or a variable assignment.
 *
 * @param string[] $words
 * @return string|null The reason to deny, or null
 */
function checkWords(array $words): ?string
{
	$count = count($words);
	for ($i = 0; $i < $count; $i++) {
		if (basename($words[$i]) !== 'git') {
			continue;
		}

		for ($j = $i + 1; $j < $count; $j++) {
			$arg = $words[$j];

			if ($arg === '-c' || str_starts_with($arg, '-c') && !str_starts_with($arg, '--')) {
				return "git -c sets configuration";
			}
			if (str_starts_with($arg, '--config-env')) {
				return "git --config-env sets configuration";
			}
			if (str_starts_with($arg, '--exec-path')) {
				return "git --exec-path runs programs from another directory";
			}
			if (in_array($arg, GIT_OPTIONS_WITH_VALUE, true)) {
				$j++;
				continue;
			}
			if (str_starts_with($arg, '-')) {
				continue;
			}

			// The subcommand
			if (str_contains($arg, '$') || str_contains($arg, '`')) {
				return "its git subcommand ($arg) is a variable and can't be checked";
			}
			if (in_array($arg, DENIED_SUBCOMMANDS, true)) {
				return "git $arg is not allowed";
			}
			break;
		}
	}
	return null;
}

function deny(string $reason): never
{
	fwrite(STDERR, "Denied by kbot git-guard: $reason. A commit message or other quoted text is never the reason; a git push, remote or config call or a -c option is. Don't try to work around this; mention it in the private note if it blocks the ticket.\n");
	exit(2);
}

set_error_handler(function (int $severity, string $message) {
	throw new ErrorException($message, 0, $severity);
});

try {
	$input = json_decode(stream_get_contents(STDIN), true, 512, JSON_THROW_ON_ERROR);
	if (($input['tool_name'] ?? '') !== 'Bash') {
		exit(0);
	}
	$command = $input['tool_input']['command'] ?? null;
	if (!is_string($command)) {
		deny("the hook input has no command");
	}
	$reason = checkCommand($command);
	if ($reason !== null) {
		deny($reason);
	}
	exit(0);
} catch (Throwable $e) {
	deny("the guard failed (" . $e->getMessage() . ")");
}
