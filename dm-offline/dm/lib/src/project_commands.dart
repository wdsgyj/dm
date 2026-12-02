// Shared by the Dart dispatcher and the generated native host.
const projectCommandAliases = {
  'b': 'build',
  't': 'test',
  'g': 'gen_snapshot',
  'a': 'analyze',
  'f': 'format',
};

String projectCommand(String name) => projectCommandAliases[name] ?? name;
