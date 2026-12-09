//
//  Subscriptions.swift
//  Podcastle
//
//  Created by Emídio Cunha on 16/06/2023.
//
//  MIT License
//
//  Copyright (c) 2025 Emídio Cunha
//
//  Permission is hereby granted, free of charge, to any person obtaining a copy
//  of this software and associated documentation files (the "Software"), to deal
//  in the Software without restriction, including without limitation the rights
//  to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//  copies of the Software, and to permit persons to whom the Software is
//  furnished to do so, subject to the following conditions:
//
//  The above copyright notice and this permission notice shall be included in all
//  copies or substantial portions of the Software.
//
//  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//  IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//  FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//  AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//  LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//  OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
//  SOFTWARE.
//

import Foundation
import UIKit
import AVFoundation
import SwiftData

extension Notification.Name {
    static let episodesChangedNotification = Notification.Name("episodesNotification")
}

struct GroupedEpisodeList:Identifiable {
    let id = UUID()
    let episode:Episode
    let children:[GroupedEpisodeList]?
}

/// An episode as plain values, safe to hand out of the actor (see siriEpisodes).
struct SiriEpisodeInfo: Sendable {
    let audio: String
    let title: String
    let showName: String
    let feed: String
    let date: Date
    let duration: Double
}

@ModelActor actor Subscriptions:NSObject, ObservableObject, Sendable {
    private var downloadCount = 0
    private var tempDuration = 0.0
    private var context: ModelContext { modelExecutor.modelContext }
    private var downloads:Downloads?
    /// Saves a Codable array to disk.
    @discardableResult nonisolated func saveArrayToDisk<T: Codable>(array: [T], filePath: String) -> Bool {
        if let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            let fullPath = documents.appendingPathComponent(filePath, isDirectory: false)
            do {
                let data = try JSONEncoder().encode(array)
                return FileManager.default.createFile(atPath: fullPath.path, contents: data, attributes: nil)
            } catch {
                print("Failed to save array to disk: \(error)")
                return false
            }
        }
        return false
    }
    
    /// Loads a Codable array from disk.
    nonisolated func loadArrayFromDisk<T: Codable>(filePath: String) -> [T]? {
        if let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            let fullPath = documents.appendingPathComponent(filePath, isDirectory: false)
            if let data = FileManager.default.contents(atPath: fullPath.path) {
                do {
                    let array = try JSONDecoder().decode([T].self, from: data)
                    return array
                } catch {
                    print("Failed to load array from disk: \(error)")
                    return nil
                }
            }
        }
        return nil
    }
    
    /// Saves plain text to disk, e.g. an episode summary.
    @discardableResult nonisolated func saveTextToDisk(_ text: String, filePath: String) -> Bool {
        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return false
        }
        let fullPath = documents.appendingPathComponent(filePath, isDirectory: false)
        do {
            try text.write(to: fullPath, atomically: true, encoding: .utf8)
            return true
        } catch {
            print("Failed to save text to disk: \(error)")
            return false
        }
    }

    /// Loads plain text from disk.
    nonisolated func loadTextFromDisk(filePath: String) -> String? {
        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return nil
        }
        let fullPath = documents.appendingPathComponent(filePath, isDirectory: false)
        return try? String(contentsOf: fullPath, encoding: .utf8)
    }

    /// Initializes the Subscriptions instance with dependencies.
    func setup(downloads:Downloads) {
        self.downloads = downloads
    }
    
    /// For "Continue Playing": the newest downloaded episode not yet played, using the
    /// same rule as the "Played" badge (under a minute left).
    func mostRecentUnplayedDownloadedEpisode(excluding episode: Episode?) -> Episode? {
        guard let episodes = try? context.fetch(FetchDescriptor<Episode>(sortBy: [SortDescriptor(\Episode.date, order: .reverse)])) else {
            return nil
        }
        let excludedID = episode?.persistentModelID
        return episodes.first { candidate in
            guard candidate.persistentModelID != excludedID else { return false }
            guard let audioURL = candidate.fullLocalUrl(.audio),
                  FileManager.default.fileExists(atPath: audioURL.path) else { return false }
            return candidate.secondsLeft() >= 60
        }
    }
    
    func mostOldUnplayedDownloadedEpisode(excluding episode: Episode?) -> Episode? {
        guard let episodes = try? context.fetch(FetchDescriptor<Episode>(sortBy: [SortDescriptor(\Episode.date, order: .reverse)])) else {
            return nil
        }
        let excludedID = episode?.persistentModelID
        return episodes.first { candidate in
            guard candidate.persistentModelID != excludedID else { return false }
            guard let audioURL = candidate.fullLocalUrl(.audio),
                  FileManager.default.fileExists(atPath: audioURL.path) else { return false }
            return candidate.secondsLeft() >= 60
        }
    }
    
    /// Loads episodes grouped by directory.
    func loadFeed() -> [GroupedEpisodeList] {
        let descriptor = FetchDescriptor<Episode>(sortBy: [SortDescriptor(\Episode.date, order: .reverse)])
        var feed: [GroupedEpisodeList] = []
        
        do {
            let episodes = try context.fetch(descriptor)
            let grouped = Dictionary(grouping: episodes, by: { $0.directory })
            feed = grouped.compactMap { _, items in
                guard let first = items.first else { return nil }
                let remainingEpisodes = items.dropFirst()
                return GroupedEpisodeList(episode: first, children: remainingEpisodes.isEmpty ? nil : remainingEpisodes.map { GroupedEpisodeList(episode: $0, children: nil)})
            }.sorted { $0.episode.date > $1.episode.date }
        } catch {
            print("Failed to fetch episodes: \(error)")
        }
        return feed
    }
    
    /// Returns directories that have no episodes yet (e.g. still being fetched).
    func loadEmptyDirectories() -> [Directory] {
        do {
            let allDirs = try context.fetch(FetchDescriptor<Directory>())
            let allEpisodes = try context.fetch(FetchDescriptor<Episode>())
            let populatedIDs = Set(allEpisodes.compactMap { $0.directory?.persistentModelID })
            return allDirs.filter { !populatedIDs.contains($0.persistentModelID) }
        } catch {
            return []
        }
    }

    /// Returns the number of podcast directories.
    func podcastCount() async -> Int {
        return await podcastDirectory()?.count ?? 0
    }
    
    /// Retrieves all podcast directories.
    func podcastDirectory() async -> [Directory]? {
        do {
            var descriptor = FetchDescriptor<Directory>()
            descriptor.includePendingChanges = false
            let directory = try context.fetch(descriptor)
            
            return directory
        }
        catch {
            return nil
        }
    }
    
    /// Saves context changes, if any.
    func save() -> Bool {
        do {
            if context.hasChanges {
                try context.save()
                return true
            }
        } catch {
            print("Failed to save context: \(error)")
        }
        return false
    }
    
    /// Saves context and posts a refresh notification.
    func saveAndRefresh() -> Bool {
        let r = save()
        
        if r {
            Task { @MainActor in
                NotificationCenter.default.post(name: Notification.Name.episodesChangedNotification, object:nil)
                updateSiriIndex()
            }
        }
        return r
    }
    
    /// Finds a directory by its unique ID.
    func findDirectory(_ id:UInt64) -> Directory? {
        do {
            let descriptor = FetchDescriptor<Directory>(predicate: #Predicate<Directory> { $0.its_id == id })
            let directory = try context.fetch(descriptor)
            
            return directory.first
        }
        catch {
            return nil
        }
    }
    
    /// Finds a directory by its feed URL.
    func findDirectory(_ url:String) -> Directory? {
        do {
            let descriptor = FetchDescriptor<Directory>(predicate: #Predicate<Directory> { $0.feed == url })
            let directory = try context.fetch(descriptor)
            
            return directory.first
        }
        catch {
            return nil
        }
    }
    
    /// Adds a new podcast directory.
    func addDirectory(_ directory:Directory) -> Bool {
        context.insert(directory)
        return saveAndRefresh()
    }
    
    /// Adds a podcast and triggers a background refresh of that podcast's feed.
    func addPodcast(_ directory: Directory) {
        _ = addDirectory(directory)
        // So Siri recognizes the new podcast's name in "Play <podcast> in Podcastle".
        PodcastleShortcuts.updateAppShortcutParameters()
        Task { await refreshSingle(directory) }
    }

    /// Downloads, parses and merges one podcast's feed, then starts its latest
    /// episode's download. Always notifies, so the pending row never spins forever.
    private func refreshSingle(_ d: Directory) async {
        guard let downloads else { return }
        do {
            let (_, success) = try await downloads.downloadFile(d.feed, localPath: d.fileName(), overwrite: true, progress: false)
            if success {
                let parser = PodcastParser()
                let items = await parser.parseRSSFeed(d)
                
                // Keep the 10 latest, plus the feed's oldest episode so it can be downloaded too.
                var toMerge = Array(items.prefix(10))
                
                if let oldest = items.min(by: { $0.date < $1.date }),
                   !toMerge.contains(where: { $0.audio == oldest.audio }) {
                    toMerge.append(oldest)
                }
                let inserted = await merge(d, episodes: toMerge, deferRefresh: true)
                if inserted.isEmpty {
                    print("Feed for '\(d.name)' parsed with no usable episodes")
                    d.fetchFailed = true
                    _ = saveAndRefresh()
                } else {
                    _ = saveAndRefresh()
                    // Download both the newest and the oldest episode.
                    var toDownload: [Episode] = []
                    if let newest = inserted.max(by: { $0.date < $1.date }) {
                        toDownload.append(newest)
                    }
                    if let oldest = inserted.min(by: { $0.date < $1.date }),
                       !toDownload.contains(where: { $0.audio == oldest.audio }) {
                        toDownload.append(oldest)
                    }
                    await downloads.checkForDownloads(toDownload)
                }
            } else {
                print("Feed download returned false for '\(d.name)'")
                d.fetchFailed = true
                _ = saveAndRefresh()
            }
        } catch {
            print("Failed to refresh new podcast '\(d.name)': \(error)")
            d.fetchFailed = true
            _ = saveAndRefresh()
        }
    }
    
    /// Removes a podcast and associated data.
    func removePodcast(_ podcast:Directory) async {
        do {
            let pid = podcast.persistentModelID
            let descriptor = FetchDescriptor<Episode>(predicate: #Predicate<Episode> { $0.directory?.persistentModelID == pid })
            let items = try context.fetch(descriptor)
            
            for podcastEpisode in items {
                let fileManager = FileManager.default
                
                if let artwork = podcastEpisode.fullLocalUrl(.artwork) {
                    try? fileManager.removeItem(at:artwork)
                    print("Removing \(artwork.path())")
                }
                if let audio = podcastEpisode.fullLocalUrl(.audio) {
                    try? fileManager.removeItem(at:audio)
                    print("Removing \(audio.path())")
                }
                context.delete(podcastEpisode)
            }
            context.delete(podcast)
        }
        catch {
            print("Unable to fetch episodes for podcast \(podcast.feed)")
        }
        _ = saveAndRefresh()
        PodcastleShortcuts.updateAppShortcutParameters()
    }

    /// Subscribed podcasts as plain values (feed URL is the ID), for Siri.
    func subscribedPodcasts() -> [(feed: String, name: String, artist: String)] {
        let directories = (try? context.fetch(FetchDescriptor<Directory>(sortBy: [SortDescriptor(\Directory.name)]))) ?? []
        return directories
            .filter { !$0.name.isEmpty }
            .map { (feed: $0.feed, name: $0.name, artist: $0.artist) }
    }

    /// The newest downloaded episode of a podcast; the player only plays local files.
    func latestDownloadedEpisode(feed: String) -> Episode? {
        guard let episodes = try? context.fetch(FetchDescriptor<Episode>(sortBy: [SortDescriptor(\Episode.date, order: .reverse)])) else {
            return nil
        }
        return episodes.first { episode in
            guard episode.directory?.feed == feed,
                  let audioURL = episode.fullLocalUrl(.audio) else { return false }
            return FileManager.default.fileExists(atPath: audioURL.path)
        }
    }
    
    /// Episode metadata for Siri's episode entities, matched by `audio` URLs or by
    /// `query` in the title or podcast name, newest first.
    func siriEpisodes(audio: [String]? = nil, query: String? = nil, limit: Int = 20) -> [SiriEpisodeInfo] {
        guard let episodes = try? context.fetch(FetchDescriptor<Episode>(sortBy: [SortDescriptor(\Episode.date, order: .reverse)])) else {
            return []
        }
        let matches = episodes.lazy.filter { episode in
            guard !episode.deleted, let directory = episode.directory else { return false }
            if let audio { return audio.contains(episode.audio) }
            if let query {
                return episode.title.localizedCaseInsensitiveContains(query)
                    || directory.name.localizedCaseInsensitiveContains(query)
            }
            return true
        }
        return matches.prefix(limit).map(siriEpisodeInfo)
    }

    private func siriEpisodeInfo(_ episode: Episode) -> SiriEpisodeInfo {
        SiriEpisodeInfo(audio: episode.audio,
                        title: episode.title,
                        showName: episode.directory?.name ?? "",
                        feed: episode.directory?.feed ?? "",
                        date: episode.date,
                        duration: episode.duration)
    }

    /// Episodes for Siri's search index, each with a signature that changes when its
    /// indexed content does.
    func siriIndexCandidates() -> [(info: SiriEpisodeInfo, signature: String)] {
        guard let episodes = try? context.fetch(FetchDescriptor<Episode>()) else { return [] }
        return episodes.compactMap { episode in
            guard !episode.deleted, episode.directory != nil, !episode.audio.isEmpty else { return nil }
            let info = siriEpisodeInfo(episode)
            return (info, "\(info.title)|\(info.showName)")
        }
    }

    /// Finds an episode by its audio URL.
    func findEpisode(_ url:String) async -> Episode? {
        do {
            let descriptor = FetchDescriptor<Episode>(predicate: #Predicate<Episode> { $0.audio == url })
            let episodes = try context.fetch(descriptor)
            
            return episodes.count > 0 ? episodes.first : nil
        }
        catch {
            return nil
        }
    }
     
    /// Checks if a podcast is subscribed by feed URL.
    func isSubscribed(_ url:String) -> Bool {
        do {
            let descriptor = FetchDescriptor<Directory>(predicate: #Predicate<Directory> { $0.feed == url })
            let dir = try context.fetch(descriptor)
            
            return dir.count > 0 ? true : false
        }
        catch {
            return false
        }
        
    }
    
    /// Checks if a podcast is subscribed by ID.
    func isSubscribed(podcastId:UInt64) -> Bool {
        return findDirectory(podcastId) != nil ? true : false  //(podcasts?.first(where: {$0.id == podcastId})) != nil
    }
    
    /// Refreshes podcast feeds in the background.
    func backgroundRefresh() async {
        print("entered backgroundRefresh")
        if let podcasts = await podcastDirectory(), let downloads, podcasts.count > 0 {
            downloadCount = podcasts.count
            // Only podcasts with no episodes at all can be marked as failed.
            let emptyBefore = Set(loadEmptyDirectories().map { $0.persistentModelID })
            var firstInsertedAcrossAll: [Episode] = []
            for p in podcasts {
                do {
                    let (_, _) = try await downloads.downloadFile(p.feed, localPath:p.fileName(), overwrite:true, progress: false)


                    let parser = PodcastParser()
                    let items = await parser.parseRSSFeed(p)
                    let inserted = await merge(p, episodes: items, deferRefresh: true)
                    if emptyBefore.contains(p.persistentModelID) {
                        // First fetch for this podcast: download only the latest episode.
                        if let latest = inserted.first {
                            firstInsertedAcrossAll.append(latest)
                        } else {
                            p.fetchFailed = true
                        }
                    } else {
                        firstInsertedAcrossAll.append(contentsOf: inserted)
                    }

                    print("Processing \(p.feed)")
                }
                catch {
                    if emptyBefore.contains(p.persistentModelID) {
                        p.fetchFailed = true
                    }
                }
            }
            _ = saveAndRefresh()
            if !firstInsertedAcrossAll.isEmpty {
                await downloads.checkForDownloads(firstInsertedAcrossAll)
            }
        }
    }

    /// Refreshes podcast feeds.
    func refresh() async {
        print("refresh")
        if let podcasts = await podcastDirectory(), let downloads, podcasts.count > 0 {
            self.downloadCount = podcasts.count
            // Only podcasts with no episodes at all can be marked as failed.
            let emptyBefore = Set(loadEmptyDirectories().map { $0.persistentModelID })
            var firstInsertedAcrossAll: [Episode] = []
            for p in podcasts {
                do {
                    let (_, _) = try await downloads.downloadFile(p.feed, localPath:p.fileName(), overwrite:true, progress:false)
                    let parser = PodcastParser()

                    let items = await parser.parseRSSFeed(p)
                    
                    // GUY CHANGED THIS   items.prefix(10)
                    
                    let inserted = await merge(p, episodes:Array(items.prefix(10)), deferRefresh: true)
                    if emptyBefore.contains(p.persistentModelID) {
                        // First fetch for this podcast: download only the latest episode.
                        if let latest = inserted.first {
                            firstInsertedAcrossAll.append(latest)
                        } else {
                            p.fetchFailed = true
                        }
                    } else {
                        firstInsertedAcrossAll.append(contentsOf: inserted)
                    }

                    print("Processing \(p.feed)")
                } catch {
                    if emptyBefore.contains(p.persistentModelID) {
                        p.fetchFailed = true
                    }
                }
            }
            // Save once and notify UI once to reduce render thrash
            _ = saveAndRefresh()
            if !firstInsertedAcrossAll.isEmpty {
                await downloads.checkForDownloads(firstInsertedAcrossAll)
            }
        }
    }
    
    /// Merges new episodes into the data model.
    func merge(_ d:Directory, episodes:[Episode], deferRefresh: Bool = false) async -> [Episode] {
        var inserted: [Episode] = []
        for podcast in episodes {
            if await findEpisode(podcast.audio) == nil {
                podcast.directory = d
                context.insert(podcast)
                inserted.append(podcast)
            }
        }
        // Save changes; if deferring, leave pending changes for caller to batch-save & notify once
        if deferRefresh {
            return inserted
        } else {
            if saveAndRefresh(), let first = inserted.first {
                await downloads?.checkForDownloads([first])
            }
            return inserted
        }
    }
}
