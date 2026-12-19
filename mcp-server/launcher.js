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
  // A relay that can list tools may still forward conflicting migration flags.
  // Probe the CLI guard before handing the client's stdin to a native process.
  const capabilities = spawnSync(cliPath, ['mcp', '--relay-capabilities'], {
    encoding: 'utf8',
    stdio: ['ignore', 'pipe', 'ignore'],
    timeout: 2000,
    killSignal: 'SIGKILL',
  });
  if (capabilities.status !== 0
      || !capabilities.stdout.split(/\s+/).includes('migration-preview-guard')) {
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
