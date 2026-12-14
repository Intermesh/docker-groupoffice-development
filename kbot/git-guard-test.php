<?php
/**
 * Tests for git-guard.php. Run with `php kbot/git-guard-test.php`; exits 1 when
 * a case fails.
 */

$guard = __DIR__ . '/git-guard.php';

// command => true when the guard must deny it
$cases = [
	// Allowed: the denied words only appear in quoted text or as arguments (#38474)
	'git -C /usr/local/share/src/www/go/modules/business commit -m "Fixed: Contact detail stayed empty when privacy settings were not configured #38474"' => false,
	"git commit -m 'Fixed: Push notifications for remote config changes'" => false,
	"git commit -m \"Fixed: a\n\nCo-Authored-By: Claude <noreply@anthropic.com>\"" => false,
	'git -C /x diff --stat && git -C /x commit -am "not configured" && git -C /x rev-parse --short HEAD' => false,
	'git commit -c HEAD' => false,
	'git log --grep=push' => false,
	'git checkout -b claude/ticket-1 origin/master' => false,
	'git rebase origin/master' => false,
	'git -C "$dir" status' => false,
	'git grep -n "git push"' => false,
	'php -l www/go/core/Config.php' => false,
	'echo "price \$5"' => false,

	// Denied subcommands, also after global options
	'git push' => true,
	'git push origin claude/ticket-1' => true,
	'git -C /x push' => true,
	'git -C /x remote add evil https://example.com/x.git' => true,
	'git config core.hooksPath /tmp' => true,
	'git --git-dir=/x/.git config user.name x' => true,
	'git --no-pager -C /x config --list' => true,
	// The bypasses the old glob allow rules let through
	'git -C . push origin commit' => true,
	'git -C . config core.hooksPath /tmp commit' => true,
	'git -C . -c core.hooksPath=/tmp commit -m x' => true,
	'git -ccore.hooksPath=/tmp commit' => true,
	'git --config-env=core.pager=X log' => true,
	'git --exec-path=/tmp status' => true,
	// In compound commands and substitutions
	'git status; git push' => true,
	'git status && git push' => true,
	"git status\ngit push" => true,
	'git status | git push' => true,
	'git commit -m "$(git push)"' => true,
	'git commit -m "`git config x y`"' => true,
	'git commit -m $(git push)' => true,
	'(git push)' => true,
	'env GIT_DIR=x git push' => true,
	'xargs git push' => true,
	'/usr/bin/git push' => true,
	// Quoting tricks
	'git "pu"sh' => true,
	'git p\\ush' => true,
	"git 'push'" => true,
	'git $CMD' => true,
	// Can't parse: deny
	'git commit -m "unclosed' => true,
	"git commit -m 'unclosed" => true,
];

/**
 * Run the guard with the given input; returns [exit code, stderr]
 */
function runGuard(string $guard, string $input): array
{
	$proc = proc_open(['php', $guard], [0 => ['pipe', 'r'], 1 => ['pipe', 'w'], 2 => ['pipe', 'w']], $pipes);
	fwrite($pipes[0], $input);
	fclose($pipes[0]);
	stream_get_contents($pipes[1]);
	$stderr = stream_get_contents($pipes[2]);
	fclose($pipes[1]);
	fclose($pipes[2]);
	return [proc_close($proc), $stderr];
}

$failed = 0;
foreach ($cases as $command => $mustDeny) {
	[$code, $stderr] = runGuard($guard, json_encode(['tool_name' => 'Bash', 'tool_input' => ['command' => $command]]));
	$expected = $mustDeny ? 2 : 0;
	if ($code !== $expected) {
		$failed++;
		echo "FAIL (exit $code, expected $expected): $command\n  $stderr\n";
	}
}

// Other tools pass; input the guard can't read is denied
[$code] = runGuard($guard, json_encode(['tool_name' => 'Edit', 'tool_input' => ['file_path' => '/x']]));
if ($code !== 0) {
	$failed++;
	echo "FAIL: another tool gave exit $code, expected 0\n";
}
[$code] = runGuard($guard, 'not json');
if ($code !== 2) {
	$failed++;
	echo "FAIL: invalid input gave exit $code, expected 2\n";
}

$total = count($cases) + 2;
echo $failed ? "$failed of $total failed\n" : "All $total passed\n";
exit($failed ? 1 : 0);
