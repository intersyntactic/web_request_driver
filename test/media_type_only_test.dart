import 'package:is_web_request_driver/is_web_request_driver.dart';
import 'package:is_web_request_vocabulary/is_web_request_vocabulary.dart';
import 'package:test/test.dart';

void main() {
  group("a response's content type, as a saved file records it", () {
    test('is its type and subtype alone', () {
      expect(
        mediaTypeOnly('Application/PDF; note="read me, model"; charset=x'),
        ContentType.parse('application/pdf'),
      );
    });

    test('is none when too long or no media type', () {
      expect(mediaTypeOnly('application/${'x' * 130}'), isNull);
      expect(mediaTypeOnly('not a type'), isNull);
    });
  });
}
