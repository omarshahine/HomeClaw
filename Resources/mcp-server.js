// Compatibility only for existing Claude Desktop entries. Swift owns stdio.
Promise.all([import('node:child_process'), import('node:path'), import('node:fs')]).then(([{ spawn }, path, fs]) => {
  const cli = path.resolve(path.dirname(fs.realpathSync(process.argv[1])), '../MacOS/homeclaw-cli');
  const child = spawn(cli, ['mcp'], { stdio: 'inherit' });
  child.on('error', () => {
    console.error('Could not launch homeclaw-cli. Please reinstall HomeClaw.');
    process.exitCode = 1;
  });
  for (const signal of ['SIGINT', 'SIGTERM', 'SIGHUP']) {
    process.on(signal, () => child.kill(signal));
  }
  child.on('exit', code => { process.exitCode = code ?? 1; });
});
