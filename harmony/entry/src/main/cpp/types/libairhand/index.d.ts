declare const airhand: {
  start(configJSON: string): number;
  stop(handle: number): void;
  call(handle: number, json: string): Promise<string>;
  pollEvent(handle: number): string | undefined;
  attach(handle: number, sid: number, surfaceId: string): boolean;
  detach(handle: number): void;
  pollSessionEvent(handle: number): string | undefined;
  sendInput(handle: number, json: string): void;
  setAudio(handle: number, enabled: boolean): void;
};
export default airhand;
