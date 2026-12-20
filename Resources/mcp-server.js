// Compatibility only for existing Claude Desktop entries. Swift owns stdio.
Promise.all([import('node:child_process'), import('node:path')]).then(([{ spawn }, path]) => {
  const cli = path.resolve(path.dirname(process.argv[1]), '../MacOS/homeclaw-cli');
  const child = spawn(cli, ['mcp'], { stdio: 'inherit' });
  for (const signal of ['SIGINT', 'SIGTERM', 'SIGHUP']) {
    process.on(signal, () => child.kill(signal));
  }
  child.on('exit', code => { process.exitCode = code ?? 1; });
});
