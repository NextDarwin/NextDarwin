// glass.swift - SwiftUI sample app: a floating Liquid Glass sidebar list that displays a full-bleed detail view extending under the sidebar, paired with a top toolbar button and a floating bottom bar of morphing glass controls.
// Copyright (c) 2026 The NextDarwin Project, SPDX-License-Identifier: MPL-2.0 OR BSD-2-Clause
import SwiftUI

@main
struct glass: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
                .frame(minWidth: 760, minHeight: 500)
        }
        .windowStyle(.hiddenTitleBar)
    }
}

struct SceneItem: Identifiable, Hashable {
    let id = UUID()
    let title: String
    let subtitle: String
    let icon: String
    let colors: [Color]
}

struct ContentView: View {
    private let scenes: [SceneItem] = [
        SceneItem(
            title: "Aurora Ridge",
            subtitle: "Subarctic Refraction Study",
            icon: "sparkles",
            colors: [.indigo, .teal, .mint]
        ),
        SceneItem(
            title: "Solar Flare",
            subtitle: "Warm Specular Highlight",
            icon: "sun.max.fill",
            colors: [.orange, .pink, .purple]
        ),
        SceneItem(
            title: "Midnight Fjord",
            subtitle: "Deep Contrast Layering",
            icon: "moon.stars.fill",
            colors: [.blue, .indigo, .black]
        )
    ]

    @State private var selection: SceneItem?
    @State private var showTools = true
    @State private var isBookmarked = false
    @Namespace private var toolbarNamespace

    var body: some View {
        NavigationSplitView {
            List(scenes, selection: $selection) { item in
                NavigationLink(value: item) {
                    Label(item.title, systemImage: item.icon)
                }
            }
            .navigationTitle("Galleries")
        } detail: {
            let active = selection ?? scenes[0]

            ZStack(alignment: .bottom) {
                LinearGradient(
                    colors: active.colors,
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .ignoresSafeArea()
                .backgroundExtensionEffect()

                VStack(spacing: 8) {
                    Image(systemName: active.icon)
                        .font(.system(size: 48, weight: .semibold))
                    Text(active.title)
                        .font(.largeTitle.bold())
                    Text(active.subtitle)
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                GlassEffectContainer(spacing: 12) {
                    HStack(spacing: 12) {
                        Button {
                            withAnimation(.bouncy) {
                                showTools.toggle()
                            }
                        } label: {
                            Label(showTools ? "Hide Tools" : "Tools", systemImage: "slider.horizontal.3")
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.interactive(), in: .capsule)
                        .glassEffectID("toggleTools", in: toolbarNamespace)

                        if showTools {
                            Button {
                                isBookmarked.toggle()
                            } label: {
                                Image(systemName: isBookmarked ? "bookmark.fill" : "bookmark")
                                    .frame(width: 34, height: 34)
                            }
                            .buttonStyle(.plain)
                            .glassEffect(
                                .regular
                                    .tint(isBookmarked ? .yellow : .clear)
                                    .interactive(),
                                in: .circle
                            )
                            .glassEffectID("bookmark", in: toolbarNamespace)

                            Button {
                            } label: {
                                Image(systemName: "square.and.arrow.up")
                                    .frame(width: 34, height: 34)
                            }
                            .buttonStyle(.plain)
                            .glassEffect(.regular.interactive(), in: .circle)
                            .glassEffectID("share", in: toolbarNamespace)
                        }
                    }
                }
                .padding(.bottom, 24)
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Bookmark", systemImage: isBookmarked ? "bookmark.fill" : "bookmark") {
                        isBookmarked.toggle()
                    }
                }
            }
        }
        .onAppear {
            if selection == nil {
                selection = scenes.first
            }
        }
    }
}

#Preview {
    ContentView()
}
