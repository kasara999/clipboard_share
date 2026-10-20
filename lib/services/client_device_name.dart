String? parseClientDeviceName(Map<String, dynamic> message) {
  final name = message['name'] as String?;
  if (name == null) return null;
  final trimmed = name.trim().split('.').first.trim();
  if (trimmed.isEmpty || trimmed.toLowerCase() == 'localhost') return null;
  return trimmed;
}
