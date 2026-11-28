/// A Dart representation of one row in the `public.users` table.
///
/// This is a "model" (a.k.a. entity/DTO): a type-safe object that mirrors the
/// database columns so the rest of the app works with `profile.fullName`
/// instead of untyped `map['full_name']`. Every future table (documents,
/// property, …) will get its own model just like this.
class UserProfile {
  const UserProfile({
    required this.id,
    required this.authUserId,
    required this.fullName,
    required this.email,
    this.phone,
    this.profilePhoto,
    required this.preferredLanguage,
    required this.biometricEnabled,
    required this.createdAt,
    required this.updatedAt,
  });

  final String id; // users.id (our own UUID)
  final String authUserId; // users.auth_user_id (links to auth.users.id)
  final String fullName;
  final String email;
  final String? phone;
  final String? profilePhoto;
  final String preferredLanguage;
  final bool biometricEnabled;
  final DateTime createdAt;
  final DateTime updatedAt;

  /// The inverse of [UserProfile.fromMap] - same column-name keys. Used by the
  /// on-device profile cache that lets a signed-in user boot without network.
  Map<String, dynamic> toMap() => {
        'id': id,
        'auth_user_id': authUserId,
        'full_name': fullName,
        'email': email,
        'phone': phone,
        'profile_photo': profilePhoto,
        'preferred_language': preferredLanguage,
        'biometric_enabled': biometricEnabled,
        'created_at': createdAt.toIso8601String(),
        'updated_at': updatedAt.toIso8601String(),
      };

  /// Builds a [UserProfile] from a row returned by Supabase (a `Map`).
  /// The keys are the exact column names from the database.
  factory UserProfile.fromMap(Map<String, dynamic> map) {
    final id = (map['id'] as String?)?.trim() ?? '';
    final authUserId = (map['auth_user_id'] as String?)?.trim() ?? '';
    if (id.isEmpty || authUserId.isEmpty) {
      throw const FormatException('Invalid profile row: missing identifier');
    }
    final now = DateTime.now().toUtc();
    return UserProfile(
      id: id,
      authUserId: authUserId,
      fullName: (map['full_name'] as String?) ?? '',
      email: (map['email'] as String?) ?? '',
      phone: map['phone'] as String?,
      profilePhoto: map['profile_photo'] as String?,
      preferredLanguage: (map['preferred_language'] as String?) ?? 'en',
      biometricEnabled: (map['biometric_enabled'] as bool?) ?? false,
      createdAt:
          DateTime.tryParse((map['created_at'] as String?) ?? '') ?? now,
      updatedAt:
          DateTime.tryParse((map['updated_at'] as String?) ?? '') ?? now,
    );
  }
}
