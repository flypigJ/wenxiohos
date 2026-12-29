import { DriveFile } from './Files'

// Only visible list/grid cells are built. A server refresh can change a
// thumbnail or a file grant without changing the id, name or size.
export class DirectoryRows implements IDataSource {
  private listeners: DataChangeListener[] = []
  private files: DriveFile[] = []
  private generation: number = 0

  replace(rows: DriveFile[]): void {
    this.files = rows
    this.generation++
    for (const listener of this.listeners) listener.onDataReloaded()
  }

  totalCount(): number { return this.files.length }
  getData(index: number): DriveFile { return this.files[index] }
  key(index: number): string { return this.generation + ':' + index }

  registerDataChangeListener(listener: DataChangeListener): void {
    if (!this.listeners.includes(listener)) this.listeners.push(listener)
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    this.listeners = this.listeners.filter((registered: DataChangeListener) => registered !== listener)
  }
}
