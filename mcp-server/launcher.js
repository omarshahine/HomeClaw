import { spawn, spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { probeMCPTools } from '../lib/socket-client.js';
import { startNodeServer } from './server.js';

const bundleSuffix = '.app/Contents/Resources/mcp-server.js';
const launcherPath = fileURLToPath(import.meta.url);
const cliPath = launcherPath.endsWith(bundleSuffix)
  ? fileURLToPath(new URL('../MacOS/homeclaw-cli', import.meta.url))
  : '/Applications/HomeClaw.app/Contents/MacOS/homeclaw-cli';

async function startNative() {
  // A general help page from an older CLI is insufficient. Check that it
  // recognizes the subcommand, without consuming the client's stdin.
  const help = spawnSync(cliPath, ['mcp', '--help'], {
    encoding: 'utf8',
    stdio: ['ignore', 'pipe', 'ignore'],
    timeout: 2000,
    killSignal: 'SIGKILL',
  });
  if (help.status !== 0 || !/^USAGE: homeclaw-cli mcp(?:\s|$)/m.test(help.stdout)) {
    return false;
  }

  try {
    const relay = await probeMCPTools();
    if (!Number.isInteger(relay?.relay_version) || relay.relay_version < 1
        || !Array.isArray(relay.tools) || relay.tools.length === 0) return false;
  } catch {
    // Older apps reject mcp_tools. The Node server can also start before the app.
    return false;
  }

  const child = spawn(cliPath, ['mcp'], { stdio: 'inherit' });
  return new Promise(resolve => {
    child.once('error', () => resolve(false));
    child.once('spawn', () => {
      const forwardInterrupt = () => child.kill('SIGINT');
      const forwardTerminate = () => child.kill('SIGTERM');
      process.on('SIGINT', forwardInterrupt);
      process.on('SIGTERM', forwardTerminate);
      child.once('exit', (code, signal) => {
        process.off('SIGINT', forwardInterrupt);
        process.off('SIGTERM', forwardTerminate);
        if (signal) process.kill(process.pid, signal);
        else process.exitCode = code;
      });
      resolve(true);
    });
  });
}

if (!await startNative()) await startNodeServer().catch(console.error);
