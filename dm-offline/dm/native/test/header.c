#include "dm_api.h"

void header_probe(void) {
  Dart_FileOpenCallback open_file = DM_OpenFile;
  Dart_EntropySource entropy = DM_GetEntropy;
  Dart_ServiceStreamListenCallback listen = DM_ServiceStreamListen;
  Dart_EmbedderInformationCallback information = DM_GetIOEmbedderInformation;
  (void)open_file;
  (void)entropy;
  (void)listen;
  (void)information;
}
