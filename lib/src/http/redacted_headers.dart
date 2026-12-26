/// Headers the logger and the error tracker redact when told nothing else.
///
/// One list for both: what is a credential does not depend on who is reading.
const List<String> defaultRedactedHeaders = [
  'Authorization',
  'Proxy-Authorization',
  'Cookie',
  'Set-Cookie',
  'X-Api-Key',
];
